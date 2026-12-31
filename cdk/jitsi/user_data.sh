#!/bin/bash

function error_exit
{
    cfn-signal --exit-code 1 --stack ${AWS::StackName} --resource Asg --region ${AWS::Region}
    exit 1
}

TOKEN=$(curl -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
INSTANCE_ID=$(curl -H "X-aws-ec2-metadata-token: $TOKEN" -s http://169.254.169.254/latest/meta-data/instance-id)

# Inserts an awslogs logging block as the first key of the named service's
# mapping, located by the service key line rather than a hardcoded line
# number so it survives upstream compose file shuffles.
function insert_logging_config() {
  local SERVICE=$1
  local FILE=$2

  TEMP_FILE=$(mktemp)
  awk -v svc="$SERVICE" -v group="${AsgAppLogGroup}" -v stream="$INSTANCE_ID-$SERVICE" '
    {
      print
      if (!done && $0 ~ "^[ \t]+" svc ":[ \t]*$") {
        match($0, /^[ \t]+/)
        indent = substr($0, 1, RLENGTH)
        print indent "    logging:"
        print indent "        driver: awslogs"
        print indent "        options:"
        print indent "            awslogs-group: " group
        print indent "            awslogs-stream: " stream
        done = 1
      }
    }' "$FILE" > "$TEMP_FILE"
  mv "$TEMP_FILE" "$FILE"
}
insert_logging_config "jvb" "/root/jitsi-docker-jitsi-meet/docker-compose.yml"
insert_logging_config "jicofo" "/root/jitsi-docker-jitsi-meet/docker-compose.yml"
insert_logging_config "prosody" "/root/jitsi-docker-jitsi-meet/docker-compose.yml"
insert_logging_config "web" "/root/jitsi-docker-jitsi-meet/docker-compose.yml"
insert_logging_config "jibri" "/root/jitsi-docker-jitsi-meet/jibri.yml"
insert_logging_config "jigasi" "/root/jitsi-docker-jitsi-meet/jigasi.yml"
insert_logging_config "etherpad" "/root/jitsi-docker-jitsi-meet/etherpad.yml"
insert_logging_config "transcriber" "/root/jitsi-docker-jitsi-meet/transcriber.yml"

echo 's3fs#${AssetsBucket} /s3 fuse _netdev,allow_other,nonempty,iam_role=${IamRole} 0 0' >> /etc/fstab
rm -rf /s3 && mkdir /s3
mount -a
mkdir -p /s3/jitsi-meet-cfg/{web,prosody/config,prosody/prosody-plugins-custom,jicofo,jvb,jigasi,jibri,transcriber,storage/{web,prosody,jibri,transcripts},tmp/web-load-test}
# stable-11509+ bind-mounts ${!CONFIG}/<service>/custom-ca read-only into
# every service for operator-supplied CA certs; create them up front rather
# than relying on docker to mkdir on the s3fs mount
mkdir -p /s3/jitsi-meet-cfg/{web,prosody,jicofo,jvb,jigasi,jibri,transcriber}/custom-ca
# containers run rootless as uid 1000 (stable-11146+) and must own the
# config/storage tree, including files left behind by earlier versions
chown -R 1000:1000 /s3/jitsi-meet-cfg

# JVB must advertise every NLB address: clients try each candidate and the NLB
# node in this instance's AZ forwards the UDP media (cross-zone is off, so the
# other nodes drop it). Read them from the NLB's network interfaces, not DNS:
# the NLB's DNS name only returns AZs with healthy targets, so while the ASG
# replaces an instance it returns the old instance's AZ alone, and a new
# instance in another AZ would advertise an address that can't reach it.
NLB_IPS=$(aws ec2 describe-network-interfaces --region ${AWS::Region} \
    --filters "Name=description,Values=ELB ${NlbFullName}" \
    --query 'NetworkInterfaces[].Association.PublicIp' --output text \
    | tr -s ' \t' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | sort | paste -sd, -)
if [ -z "$NLB_IPS" ]; then
    echo "No public addresses found on the NLB's network interfaces"
    error_exit
fi
echo "JVB will advertise the NLB addresses $NLB_IPS"

/root/check-secrets.py ${AWS::Region} ${SecretArn}

# the instance secret and the generated .env hold credentials: root-only
# (umask 077 around the writes; chmod also fixes files from an earlier boot)
mkdir -p /opt/oe/patterns
chmod 700 /opt/oe/patterns
SECRET_NAME=$(aws secretsmanager describe-secret --secret-id ${SecretArn} | jq -r .Name)
OLD_UMASK=$(umask)
umask 077
aws ssm get-parameter \
    --name "/aws/reference/secretsmanager/$SECRET_NAME" \
    --with-decryption \
    --query Parameter.Value \
| jq -r . > /opt/oe/patterns/instance.json
umask "$OLD_UMASK"
chmod 600 /opt/oe/patterns/instance.json

JICOFO_AUTH_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .JICOFO_AUTH_PASSWORD)
JVB_AUTH_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .JVB_AUTH_PASSWORD)
JIGASI_XMPP_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .JIGASI_XMPP_PASSWORD)
JIBRI_RECORDER_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .JIBRI_RECORDER_PASSWORD)
JIBRI_XMPP_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .JIBRI_XMPP_PASSWORD)
JIGASI_TRANSCRIBER_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .JIGASI_TRANSCRIBER_PASSWORD)

JITSI_IMAGE_VERSION=$(cat /root/jitsi-image-version)
# custom .env
CUSTOM_DOT_ENV_CONFIG="# no custom config defined"
if [[ "${CustomDotEnvParameterArn}" != "" ]]; then
    CUSTOM_DOT_ENV_CONFIG_TITLE="# custom config fetched from ${CustomDotEnvParameterArn}"
    CUSTOM_DOT_ENV_CONFIG_VALUE=$(aws ssm get-parameter --name "${CustomDotEnvParameterArn}" --with-decryption --output text --query Parameter.Value)
    CUSTOM_DOT_ENV_CONFIG=$(printf "%s\n\n%s" "$CUSTOM_DOT_ENV_CONFIG_TITLE" "$CUSTOM_DOT_ENV_CONFIG_VALUE")
fi
umask 077
cat <<EOF > /root/jitsi-docker-jitsi-meet/.env
CONFIG=/s3/jitsi-meet-cfg
HTTP_PORT=80
HTTPS_PORT=443
TZ=UTC
PUBLIC_URL=https://${Hostname}
JVB_ADVERTISE_IPS=$NLB_IPS
ENABLE_LETSENCRYPT=0
JIGASI_PORT_MIN=20000
JIGASI_PORT_MAX=20040
JITSI_IMAGE_VERSION=$JITSI_IMAGE_VERSION

JICOFO_AUTH_PASSWORD=$JICOFO_AUTH_PASSWORD
JVB_AUTH_PASSWORD=$JVB_AUTH_PASSWORD
JIGASI_XMPP_PASSWORD=$JIGASI_XMPP_PASSWORD
JIGASI_TRANSCRIBER_PASSWORD=$JIGASI_TRANSCRIBER_PASSWORD
JIBRI_RECORDER_PASSWORD=$JIBRI_RECORDER_PASSWORD
JIBRI_XMPP_PASSWORD=$JIBRI_XMPP_PASSWORD

$CUSTOM_DOT_ENV_CONFIG
EOF
umask "$OLD_UMASK"
chmod 600 /root/jitsi-docker-jitsi-meet/.env

# Upstream Jibri logs org.jitsi.* at FINE. At that level its config loader
# (logger org.jitsi.jibri.config) prints the resolved XMPP login config,
# JIBRI_RECORDER_PASSWORD and JIBRI_XMPP_PASSWORD included, to the container
# log, which the awslogs driver ships to CloudWatch. The container rebuilds
# its logging.properties from /defaults on every start, so mount upstream's
# own file from the image plus a cap on that one logger over /defaults.
systemctl start docker
mkdir -p /root/jitsi-docker-jitsi-meet/oe
docker run --rm --entrypoint cat ghcr.io/jitsi/jibri:$JITSI_IMAGE_VERSION /defaults/logging.properties \
    > /root/jitsi-docker-jitsi-meet/oe/jibri-logging.properties \
    || error_exit
grep -q '^handlers' /root/jitsi-docker-jitsi-meet/oe/jibri-logging.properties || error_exit
cat <<EOF >> /root/jitsi-docker-jitsi-meet/oe/jibri-logging.properties

# OE patterns: keep the config loader from logging resolved values (XMPP passwords)
org.jitsi.jibri.config.level = INFO
EOF
# Jibri's Chrome opens the meeting at PUBLIC_URL. Resolve the site hostname to
# the Docker host inside the Jibri container so it loads the meeting from the
# web container's published HTTPS port on this instance, rather than through
# the NAT gateway and the load balancers (where AlbIngressCidr would have to
# allow the NAT gateway's address). The web container serves a self-signed
# certificate, so Chrome ignores certificate errors: upstream's
# IGNORE_CERTIFICATE_ERRORS, and the same flag appended to CHROMIUM_FLAGS when
# a custom .env sets them (they replace upstream's flag list).
cat <<EOF > /root/jitsi-docker-jitsi-meet/jibri.oe.yml
services:
    jibri:
        volumes:
            - ./oe/jibri-logging.properties:/defaults/logging.properties:ro
        extra_hosts:
            - "${Hostname}:host-gateway"
        environment:
            - IGNORE_CERTIFICATE_ERRORS=true
            - CHROMIUM_FLAGS=\${!CHROMIUM_FLAGS:+\$CHROMIUM_FLAGS,--ignore-certificate-errors}
EOF

# start.sh and stop.sh must use the same compose files: "docker compose down"
# with only docker-compose.yml leaves the optional services (jibri, jigasi,
# transcriber, etherpad) running, and their network with them
cat <<EOF > /root/compose-files.sh
#!/usr/bin/env bash
# prints the docker compose -f arguments for the services enabled in .env
cd /root/jitsi-docker-jitsi-meet
DOCKER_FILES="-f docker-compose.yml"
if grep -q '^ENABLE_RECORDING=1' .env; then
  DOCKER_FILES="\$DOCKER_FILES -f jibri.yml -f jibri.oe.yml"
fi
if grep -q '^ENABLE_TRANSCRIPTIONS=1' .env; then
  DOCKER_FILES="\$DOCKER_FILES -f transcriber.yml"
fi
if grep -q '^ETHERPAD_URL_BASE=' .env; then
  DOCKER_FILES="\$DOCKER_FILES -f etherpad.yml"
fi
if grep -q '^JIGASI_SIP_URI=' .env; then
  DOCKER_FILES="\$DOCKER_FILES -f jigasi.yml"
fi
echo "\$DOCKER_FILES"
EOF
cat <<EOF > /root/start.sh
#!/usr/bin/env bash
cd /root/jitsi-docker-jitsi-meet
docker compose \$(/root/compose-files.sh) up -d
EOF
cat <<EOF > /root/stop.sh
#!/usr/bin/env bash
cd /root/jitsi-docker-jitsi-meet
docker compose \$(/root/compose-files.sh) down
EOF
cat <<EOF > /root/restart.sh
#!/usr/bin/env bash
/root/stop.sh && /root/start.sh
EOF
chmod 755 /root/compose-files.sh
chmod 755 /root/start.sh
chmod 755 /root/stop.sh
chmod 755 /root/restart.sh

cat <<EOF > /etc/systemd/system/jitsi.service
[Unit]
Description=jitsi
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/root/start.sh
ExecStop=/root/stop.sh
WorkingDirectory=/root/jitsi-docker-jitsi-meet

[Install]
WantedBy=multi-user.target
EOF
# custom-config.js
CUSTOM_CONFIG_JS_CONFIG="// no custom config defined"
if [[ "${CustomConfigJsParameterArn}" != "" ]]; then
    CUSTOM_CONFIG_JS_CONFIG_TITLE="// custom config fetched from ${CustomConfigJsParameterArn}"
    CUSTOM_CONFIG_JS_CONFIG_VALUE=$(aws ssm get-parameter --name "${CustomConfigJsParameterArn}" --with-decryption --output text --query Parameter.Value)
    CUSTOM_CONFIG_JS_CONFIG=$(printf "%s\n\n%s" "$CUSTOM_CONFIG_JS_CONFIG_TITLE" "$CUSTOM_CONFIG_JS_CONFIG_VALUE")
fi
# custom-interface_config.js
CUSTOM_INTERFACE_CONFIG_JS_CONFIG="// no custom config defined"
if [[ "${CustomInterfaceConfigJsParameterArn}" != "" ]]; then
    CUSTOM_INTERFACE_CONFIG_JS_CONFIG_TITLE="// custom config fetched from ${CustomInterfaceConfigJsParameterArn}"
    CUSTOM_INTERFACE_CONFIG_JS_CONFIG_VALUE=$(aws ssm get-parameter --name "${CustomInterfaceConfigJsParameterArn}" --with-decryption --output text --query Parameter.Value)
    CUSTOM_INTERFACE_CONFIG_JS_CONFIG=$(printf "%s\n\n%s" "$CUSTOM_INTERFACE_CONFIG_JS_CONFIG_TITLE" "$CUSTOM_INTERFACE_CONFIG_JS_CONFIG_VALUE")
fi
echo "$CUSTOM_CONFIG_JS_CONFIG" > /s3/jitsi-meet-cfg/web/custom-config.js
echo "$CUSTOM_INTERFACE_CONFIG_JS_CONFIG" > /s3/jitsi-meet-cfg/web/custom-interface_config.js

systemctl enable jitsi.service
systemctl start jitsi.service
success=$?

URL="https://${Hostname}"
TIMEOUT=15
MAX_RETRIES=10

# Only check the site if the service start was successful. --resolve points
# just this request at 127.0.0.1. Don't add the hostname to /etc/hosts: Docker's
# DNS forwards container lookups to the host's resolver, which answers from
# /etc/hosts, so Jibri's Chrome would open the meeting URL on its own loopback
# and every recording would fail with ERR_CONNECTION_REFUSED (4.5.0).
if [ $success -eq 0 ]; then
    for ((i=1; i<=MAX_RETRIES; i++)); do
        curl --silent --insecure --fail --max-time $TIMEOUT --output /dev/null \
            --resolve "${Hostname}:443:127.0.0.1" "$URL"
        if [ $? -eq 0 ]; then
            echo "Successfully reached $URL"
            success=0  # Indicate success
            break
        fi
        echo "Attempt $i/$MAX_RETRIES to reach $URL failed...retrying in $TIMEOUT seconds..."
        sleep $TIMEOUT
    done

    if [ $i -gt $MAX_RETRIES ]; then
        echo "Failed to reach $URL after $MAX_RETRIES attempts."
        success=1  # Indicate failure
    fi
else
    echo "Service failed to start. Skipping URL checks."
    success=1  # Indicate failure
fi

#
# cloudformation signal
#
cfn-signal --exit-code $success --stack ${AWS::StackName} --resource Asg --region ${AWS::Region}
