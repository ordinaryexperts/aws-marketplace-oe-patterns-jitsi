# 4.5.1

* Fix: with recording enabled (`ENABLE_RECORDING=1`), every recording failed on 4.5.0: Jibri's browser couldn't open the meeting ("Failed to join the call", `ERR_CONNECTION_REFUSED`). The boot script added the site's hostname to the instance's `/etc/hosts` as `127.0.0.1` for its own readiness check, and Docker's DNS passes container lookups to the instance's resolver, which answers from `/etc/hosts`, so Jibri opened the meeting on its own loopback. The boot script no longer writes to `/etc/hosts`; its readiness check points only its own request at the instance. Jibri now resolves the site's hostname to the Docker host and loads the meeting from the web container on the same instance, so recording doesn't depend on `AlbIngressCidr`. The web container serves a self-signed certificate, so Jibri's browser runs with upstream's `IGNORE_CERTIFICATE_ERRORS` setting, and if your custom `.env` parameter sets `CHROMIUM_FLAGS`, `--ignore-certificate-errors` is appended to them. Updating the stack replaces the instance and applies the fix
* Fix: `/root/stop.sh` (also the `ExecStop` of `jitsi.service`) ran `docker compose down` with only the base compose file, so it left Jibri, Jigasi, the transcriber and Etherpad running. `start.sh` and `stop.sh` now use the same compose file list, from the new `/root/compose-files.sh`
* README: step-by-step instructions for rotating the Jibri passwords after the 4.5.0 log leak fix, under [Rotating the Jibri passwords after upgrading to 4.5.0](README.md#rotating-the-jibri-passwords-after-upgrading-to-450). If you ran recording before 4.5.0, update to 4.5.1 first, then follow them
* Bump versioned AMI parameter to `AsgAmiIdv451`

# 4.5.0

* Base image is now Debian 13 (trixie) instead of Ubuntu 24.04: Debian provides free security updates for its full package set, where Ubuntu LTS puts many fixes behind Ubuntu Pro
* The default SSH user is now `admin` (was `ubuntu`). Update any SSH scripts or key-pair access that log in as `ubuntu`; Session Manager access is unchanged
* Docker Engine is now installed from Docker's official Debian apt repository instead of the get.docker.com convenience script
* Upgrading to Jitsi version stable-11653 (from stable-11509-2)
  * New web options, all settable through the custom `.env` parameter: `ENABLE_PRECALL_TEST` (with `PRECALL_TEST_ICE_URL` / `PRECALL_TEST_HELP_URL`), `ENABLE_AUDIO_OUTPUT_MANAGER` / `AUDIO_OUTPUT_SWITCH_TIMEOUT`, `SHOW_PREJOIN_AUDIO_TEST`, `DISABLE_PREJOIN_AUDIO_CHOICE`, `DISABLE_PERMISSION_GUIDANCE_DIALOG`, `DISABLE_PERMISSION_PROMPT_DIALOG` and `DISABLED_MEDIA_NOTIFICATIONS`
  * The new audio-output manager, the prejoin audio test and the camera/microphone permission dialogs are on by default upstream; set `ENABLE_AUDIO_OUTPUT_MANAGER=0`, `SHOW_PREJOIN_AUDIO_TEST=0`, `DISABLE_PERMISSION_GUIDANCE_DIALOG=1` or `DISABLE_PERMISSION_PROMPT_DIALOG=1` in the custom `.env` parameter to turn them off
  * `ENABLE_SHARED_DOCUMENT_RANDOM_NAME` (Etherpad) is now passed to jicofo whenever it is set, including `0`; unset keeps jicofo's own default
* Fix: video and audio could fail ("black screen") for every meeting that goes through the video bridge (3 or more participants, or 2 when peer-to-peer can't connect) after the instance was replaced by a stack update, an `AsgReprovisionString` change or an Auto Scaling health replacement. At boot the instance resolved the site's DNS name to find the load balancer addresses for the video bridge to advertise, but a Network Load Balancer's DNS name returns only the Availability Zones that have healthy targets, so during a replacement the new instance could advertise only the old instance's zone. When the new instance landed in the other zone, that address could not reach it. The instance now reads every load balancer address from the load balancer's network interfaces (new `ec2:DescribeNetworkInterfaces` permission on the instance role). Updating the stack to this version replaces the instance and fixes an affected deployment
* Fix: with recording enabled (`ENABLE_RECORDING=1`), Jibri wrote its two internal XMPP passwords (`JIBRI_RECORDER_PASSWORD`, `JIBRI_XMPP_PASSWORD`) to its container log at startup, which is shipped to the stack's CloudWatch application log group, and to its debug log under `jitsi-meet-cfg/storage/jibri/logs/` in the assets bucket. Upstream Jibri logs at debug level, and its config loader prints the resolved login settings. Jibri now runs with upstream's logging configuration plus that one logger capped at INFO. These accounts are only reachable inside the instance (XMPP is not exposed by the load balancers). If you enabled recording on an earlier version, rotate both passwords after upgrading and delete the old logs: the CloudWatch streams named `<instance id>-jibri`, and the Jibri log files under `jitsi-meet-cfg/jibri/logs/` (4.0.0 to 4.2.0) and `jitsi-meet-cfg/storage/jibri/logs/` (4.3.0 and later) in the assets bucket. Changing the secret is not enough on its own, because Prosody keeps the existing accounts and their passwords in the assets bucket. Step-by-step instructions are in the README under [Rotating the Jibri passwords after upgrading to 4.5.0](README.md#rotating-the-jibri-passwords-after-upgrading-to-450)
* The instance secret file (`/opt/oe/patterns/instance.json`) and the generated Jitsi `.env` are now written root-only (mode 600)
* Upgrade oe-patterns-cdk-common 4.7.0 -> 4.9.0: the ASG system log group (boot and OS logs) now keeps events for 90 days instead of 2 years. On stack update CloudFormation changes the retention in place and CloudWatch then expires system log events older than 90 days. The application log group keeps 2 years
* Shared provisioning scripts 1.9.1 -> 1.13.0
* Bump versioned AMI parameter to `AsgAmiIdv450`

# 4.4.0

* Upgrading to Jitsi version stable-11509-2 (from stable-11248)
  * Jibri's Chrome distrusts the compromised eMudhra intermediate CA keys (stable-11248-1)
  * Upstream adds a read-only `${CONFIG}/<service>/custom-ca` mount to every service for operator CA certificates; `user_data.sh` now creates those directories on the S3 config mount so containers start cleanly
  * The `VIDEOQUALITY_*_SCALABILITY_MODE_ENABLED` variables were removed upstream (this pattern doesn't set them; remove them from a custom `.env` parameter if you set them yourself)
  * The web container disables HTTP/2 and moves to Node 26 (stable-11509-2)
* Fix: the NLB target group that forwards TCP 443 to the ALB health-checked with plain HTTP against the ALB's TLS listener, so it was always unhealthy (traffic only flowed because the NLB fails open when every target is unhealthy). It now health-checks over HTTPS.
* Upgrade oe-patterns-cdk-common 4.5.2 -> 4.7.0 (no change to this stack's resources; this pattern has no Aurora database)
* devenv 2.8.6 -> 2.8.7
* Bump versioned AMI parameter to `AsgAmiIdv440`

# 4.3.0

* Upgrading to Jitsi version stable-11248
* Containers run rootless (uid 1000) as of stable-11146: the config/storage tree on the assets bucket is now chown'ed to 1000:1000 at boot, including files left behind by earlier versions, and the storage/transcriber directories are created up front
* CloudWatch logging blocks are inserted into the upstream compose files by service name instead of hardcoded line numbers, so they survive upstream compose file changes
* Bump oe-patterns-cdk-common 4.5.1 -> 4.5.2 (Lambda runtime python3.10 -> python3.13; AWS blocks creation of python3.10 functions since 2026-07-31)
* Fixed NLB UDP target groups always reporting unhealthy: UDP target groups now health-check on TCP 80 and the instance security group allows the NLB's health-check probes on TCP 80. Previously every JVB/Jigasi UDP target showed Target.FailedHealthChecks on all deployments (traffic still flowed because NLBs fail open).
* Upgrade devenv to 2.8.6 (pytest available in-container) and add CDK unit tests (`cdk/tests/unit`, run with `make test-unit`).

# 4.2.0

* Upgrading to Jitsi version stable-11031
* Fixing boto3 install failure on Ubuntu 24.04 AMI (PEP 668 externally-managed-environment)

# 4.1.1

* Upgrading to Ubuntu 24.04
* Upgrading to Jitsi version stable-10888
* FOSSonCloud rebranding

# 4.0.0

* Upgrading to Jitsi version stable-9823
* Upgrading to docker-based deployment
* Use NLB --> ALB instead of EC2/EIP
* Use ACM instead of Let's Encrypt for SSL
* Adding CustomDotEnvParameterArn parameter
* Adding CustomConfigJsParameterArn parameter
* Adding CustomInterfaceConfigJsParameterArn parameter

# 3.0.0

* Upgrading to Jitsi version 2.0.8960-1
* Upgrading to devenv container
* Upgrading to Ubuntu 22.04
* Upgrading to ASG common library (changes parameter names)
* Upgrade to CDK version 2.44.0
* Adding nginx logs to CloudWatch

# 2.2.0

* Upgrading to Jitsi version 2.0.6726-1

# 2.1.0

* Upgrade to CDK version 1.87.1
* Upgrading to Jitsi version 2.0.6433-1
* Fixing AppLogGroup permissions
* Adding prosody.err to CloudWatch logs
* Prosody cert permission fix
* updates to plf generation

# 2.0.0

* Upgrading to Jitsi version 2.0.6293-1
* Moving to common Makefile
* Upgrading VPC common library (changes parameter names)
* Disabling recording and live stream buttons
* Disable default apache site

# 1.0.4

* Fixing `make deploy` command

# 1.0.3

* Adding vpc domain for EIP

# 1.0.2

* Remove Let's Encrypt email param

# 1.0.1

* Tweak to Route 53 parameter and documentation

# 1.0.0

* Adding taskcat tests
* Run taskcat via GitHub Actions
* Linting fixes
* PLF config (WIP)

# 0.1.0

* Initial commit
* Move jitsi download to AMI build
