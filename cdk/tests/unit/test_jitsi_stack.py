import json
import re

import aws_cdk as core
import aws_cdk.assertions as assertions
from aws_cdk.assertions import Match

from jitsi.jitsi_stack import JitsiStack


def synth():
    app = core.App()
    stack = JitsiStack(app, "jitsi")
    return assertions.Template.from_stack(stack)


def test_asg_sg_allows_udp_10000_from_nlb_sg():
    t = synth()
    t.has_resource_properties("AWS::EC2::SecurityGroupIngress", Match.object_like({
        "IpProtocol": "udp",
        "FromPort": 10000,
        "ToPort": 10000,
        "GroupId": {"Ref": "AsgSg"},
        "SourceSecurityGroupId": {"Ref": "NlbSg"},
    }))


def test_asg_sg_allows_tcp_80_health_check_from_nlb_sg():
    # The NLB's UDP target groups health-check on TCP 80; those probes come
    # from the NLB security group and must be allowed into the ASG instances,
    # otherwise every UDP target is permanently unhealthy.
    t = synth()
    t.has_resource_properties("AWS::EC2::SecurityGroupIngress", Match.object_like({
        "IpProtocol": "tcp",
        "FromPort": 80,
        "ToPort": 80,
        "GroupId": {"Ref": "AsgSg"},
        "SourceSecurityGroupId": {"Ref": "NlbSg"},
    }))


def test_udp_target_groups_health_check_on_tcp_80():
    # JVB/Jigasi only listen on UDP, so the default health check (TCP on the
    # traffic port) can never succeed; the UDP target groups must probe nginx
    # on TCP 80 instead.
    t = synth()
    udp_tgs = t.find_resources("AWS::ElasticLoadBalancingV2::TargetGroup",
                               {"Properties": {"Protocol": "UDP"}})
    assert len(udp_tgs) == 1 + 41  # JVB 10000 + Jigasi 20000-20040
    for logical_id, tg in udp_tgs.items():
        props = tg["Properties"]
        assert props.get("HealthCheckProtocol") == "TCP", logical_id
        assert props.get("HealthCheckPort") == "80", logical_id


def test_nlb_https_target_group_health_checks_over_https():
    # The NLB forwards TCP 443 to the ALB's TLS listener; a plain-HTTP health
    # check against port 443 can never pass, leaving the target permanently
    # unhealthy (traffic only flowed because the NLB fails open).
    t = synth()
    t.has_resource_properties("AWS::ElasticLoadBalancingV2::TargetGroup", Match.object_like({
        "Port": 443,
        "Protocol": "TCP",
        "TargetType": "alb",
        "HealthCheckProtocol": "HTTPS",
    }))


def launch_template_user_data(t):
    lts = t.find_resources("AWS::EC2::LaunchTemplate")
    assert len(lts) == 1
    lt = next(iter(lts.values()))
    return json.dumps(lt["Properties"]["LaunchTemplateData"]["UserData"])


def test_ami_parameter_is_versioned_for_this_release():
    # a new parameter name per release makes CloudFormation pick up the new
    # AMI default on stack update instead of reusing the previous value
    t = synth()
    params = t.to_json()["Parameters"]
    assert "AsgAmiIdv451" in params
    assert not any(p.startswith("AsgAmiIdv") and p != "AsgAmiIdv451" for p in params)


def test_user_data_writes_secret_files_root_only():
    # instance.json and the generated .env hold every Jitsi service password;
    # they must be written under umask 077 and end up mode 600
    ud = launch_template_user_data(synth())
    secret_write = ud.index("> /opt/oe/patterns/instance.json")
    assert ud.rindex("umask 077", 0, secret_write) > ud.index("chmod 700 /opt/oe/patterns")
    assert "chmod 600 /opt/oe/patterns/instance.json" in ud
    env_write = ud.index("cat <<EOF > /root/jitsi-docker-jitsi-meet/.env")
    assert ud.rindex("umask 077", 0, env_write) > secret_write
    assert "chmod 600 /root/jitsi-docker-jitsi-meet/.env" in ud
    assert "set -x" not in ud


def test_jibri_runs_with_config_logger_capped_at_info():
    # Upstream Jibri logs org.jitsi.* at FINE, and at that level its config
    # loader (logger org.jitsi.jibri.config) prints the resolved XMPP login
    # config, JIBRI_RECORDER_PASSWORD and JIBRI_XMPP_PASSWORD included, to the
    # container log, which the awslogs driver ships to CloudWatch. The stack
    # must run Jibri with upstream's logging.properties plus that cap.
    ud = launch_template_user_data(synth())
    assert "--entrypoint cat ghcr.io/jitsi/jibri:$JITSI_IMAGE_VERSION /defaults/logging.properties" in ud
    assert "org.jitsi.jibri.config.level = INFO" in ud
    assert "./oe/jibri-logging.properties:/defaults/logging.properties:ro" in ud
    # start.sh adds the override whenever it adds jibri.yml
    assert '-f jibri.yml -f jibri.oe.yml' in ud


def test_jvb_advertises_every_nlb_address_not_dns():
    # The NLB's DNS name only returns the AZs that have healthy targets. While
    # the ASG replaces the instance (stack update, reprovision, health
    # replacement) only the old instance's AZ is healthy, so resolving the
    # name at boot made JVB advertise an NLB node in the wrong AZ: with
    # cross-zone off that node drops the UDP media (black screen). JVB must
    # advertise every NLB address, read from the NLB's network interfaces.
    t = synth()
    ud = launch_template_user_data(t)
    assert "dig " not in ud
    assert "aws ec2 describe-network-interfaces" in ud
    assert 'Name=description,Values=ELB ${NlbFullName}' in ud
    assert "JVB_ADVERTISE_IPS=$NLB_IPS" in ud
    lt = next(iter(t.find_resources("AWS::EC2::LaunchTemplate").values()))
    sub_vars = lt["Properties"]["LaunchTemplateData"]["UserData"]["Fn::Base64"]["Fn::Sub"][1]
    assert sub_vars["NlbFullName"] == {"Fn::GetAtt": ["AppNlb", "LoadBalancerFullName"]}


def test_instance_role_can_list_nlb_network_interfaces():
    t = synth()
    roles = t.find_resources("AWS::IAM::Role")
    actions = []
    for role in roles.values():
        for policy in role["Properties"].get("Policies", []):
            for stmt in policy["PolicyDocument"]["Statement"]:
                a = stmt["Action"]
                actions += a if isinstance(a, list) else [a]
    assert "ec2:DescribeNetworkInterfaces" in actions


def test_stop_uses_the_same_compose_files_as_start():
    # "docker compose down" with only docker-compose.yml left jibri (and the
    # other optional services) running; start.sh and stop.sh must share the
    # compose file list
    ud = launch_template_user_data(synth())
    assert "cat <<EOF > /root/compose-files.sh" in ud
    assert "docker compose \\\\$(/root/compose-files.sh) up -d" in ud
    assert "docker compose \\\\$(/root/compose-files.sh) down" in ud
    assert "\\ndocker compose down\\n" not in ud


def test_site_hostname_is_not_pointed_at_loopback():
    # Docker's DNS forwards container lookups to systemd-resolved, which
    # answers from /etc/hosts. An /etc/hosts entry for the site hostname made
    # Jibri's Chrome open the meeting URL on its own loopback, so every
    # recording failed. The boot check resolves the name for its own request.
    with open("jitsi/user_data.sh") as f:
        code = [l for l in f.read().splitlines() if not l.lstrip().startswith("#")]
    assert not any("/etc/hosts" in l for l in code)
    assert any('--resolve "${Hostname}:443:127.0.0.1"' in l for l in code)


def jibri_override_as_written(t):
    # jibri.oe.yml as the instance writes it: CloudFormation's Fn::Sub turns
    # ${!X} into ${X} and fills in the variables, then the unquoted bash
    # heredoc turns \$ into $
    lt = next(iter(t.find_resources("AWS::EC2::LaunchTemplate").values()))
    body = lt["Properties"]["LaunchTemplateData"]["UserData"]["Fn::Base64"]["Fn::Sub"][0]
    start = body.index("cat <<EOF > /root/jitsi-docker-jitsi-meet/jibri.oe.yml\n")
    start = body.index("\n", start) + 1
    heredoc = body[start:body.index("\nEOF\n", start)]

    def sub(m):
        name = m.group(1)
        return "${" + name[1:] + "}" if name.startswith("!") else "<" + name + ">"
    return re.sub(r"\$\{([^}]*)\}", sub, heredoc).replace("\\$", "$")


def test_jibri_reaches_the_site_on_this_instance():
    # Jibri's Chrome opens the meeting at PUBLIC_URL. Through the public DNS
    # name it would leave via the NAT gateway and need AlbIngressCidr to allow
    # the NAT address; the site hostname resolves to the Docker host instead,
    # whose HTTPS port is the web container (self-signed certificate)
    override = jibri_override_as_written(synth())
    assert '- "<Hostname>:host-gateway"' in override
    assert "- IGNORE_CERTIFICATE_ERRORS=true" in override
    # custom CHROMIUM_FLAGS replace upstream's flag list, so the flag is
    # appended to them (compose interpolation, empty when unset)
    assert ("- CHROMIUM_FLAGS=${CHROMIUM_FLAGS:+$CHROMIUM_FLAGS,--ignore-certificate-errors}"
            in override)
