# ==============================================================================
# Data sources: availability zones and public Ubuntu images
# ==============================================================================

# Available AZs in la-north-2.
data "huaweicloud_availability_zones" "available" {
  state = "available"
}

# Public Ubuntu server images (x86), newest first.
data "huaweicloud_images_images" "ubuntu" {
  visibility     = "public"
  os             = "Ubuntu"
  architecture   = "x86"
  name_regex     = "Ubuntu [0-9]+\\.04"
  sort_key       = "created_at"
  sort_direction = "desc"
}

locals {
  # First available AZ, unless overridden through a variable.
  availability_zone = var.availability_zone != "" ? var.availability_zone : data.huaweicloud_availability_zones.available.names[0]

  # Image selection: prefer Ubuntu 24.04, fall back to Ubuntu 22.04, then to
  # any other Ubuntu version available in the region.
  ubuntu_images = [
    for img in data.huaweicloud_images_images.ubuntu.images : img
    if !can(regex("ARM", upper(img.name)))
  ]
  ubuntu_2404 = [for img in local.ubuntu_images : img if can(regex("^Ubuntu 24\\.04", img.name))]
  ubuntu_2204 = [for img in local.ubuntu_images : img if can(regex("^Ubuntu 22\\.04", img.name))]

  selected_image = (
    length(local.ubuntu_2404) > 0 ? local.ubuntu_2404[0] :
    length(local.ubuntu_2204) > 0 ? local.ubuntu_2204[0] :
    local.ubuntu_images[0]
  )

  # allowed_source_ip normalized to CIDR notation (append /32 to a bare IP).
  allowed_source_cidr = can(cidrhost(var.allowed_source_ip, 0)) ? var.allowed_source_ip : "${var.allowed_source_ip}/32"
}

# ==============================================================================
# Network: VPC and subnet
# ==============================================================================

resource "huaweicloud_vpc" "vpc" {
  name = "litellm-vpc"
  cidr = "172.16.0.0/16"
}

resource "huaweicloud_vpc_subnet" "subnet" {
  name       = "litellm-subnet"
  cidr       = "172.16.1.0/24"
  gateway_ip = "172.16.1.1"
  vpc_id     = huaweicloud_vpc.vpc.id
}

# ==============================================================================
# Security group: liteLLM-sg
#   - SSH only from the single allowed source IP
#   - TCP 4000 (liteLLM) for the clients coming through the NAT gateway DNAT
#   - All IPv4 egress so the ECS reaches the NAT gateway (SNAT) and, through
#     it, the Huawei Cloud MaaS service. Security groups are stateful, so the
#     reply traffic of every allowed flow is permitted automatically.
#
# NOTE: no ICMP (ping) rule is defined on purpose: the public NAT gateway DNAT
# only supports TCP/UDP/all-port rules, so ping through the EIP is not possible
# in this architecture anyway.
# ==============================================================================

resource "huaweicloud_networking_secgroup" "litellm_sg" {
  name        = "liteLLM-sg"
  description = "Security group for the liteLLM ECS behind the public NAT gateway"
}

resource "huaweicloud_networking_secgroup_rule" "allow_ssh" {
  security_group_id = huaweicloud_networking_secgroup.litellm_sg.id
  description       = "Allow SSH (TCP 22) from the allowed source IP only"
  direction         = "ingress"
  ethertype         = "IPv4"
  protocol          = "tcp"
  ports             = "22"
  remote_ip_prefix  = local.allowed_source_cidr
}

resource "huaweicloud_networking_secgroup_rule" "litellm_api" {
  security_group_id = huaweicloud_networking_secgroup.litellm_sg.id
  description       = "Allow the liteLLM service (TCP 4000) reached through the NAT gateway DNAT rule"
  direction         = "ingress"
  ethertype         = "IPv4"
  protocol          = "tcp"
  ports             = "4000"
  remote_ip_prefix  = "0.0.0.0/0"
}

resource "huaweicloud_networking_secgroup_rule" "allow_egress" {
  security_group_id = huaweicloud_networking_secgroup.litellm_sg.id
  description       = "Allow all IPv4 egress through the NAT gateway (SNAT) to MaaS/internet"
  direction         = "egress"
  ethertype         = "IPv4"
  remote_ip_prefix  = "0.0.0.0/0"
}

# ==============================================================================
# EIP: dedicated bandwidth (PER), dynamic BGP (5_bgp), billed by traffic,
# pay-per-use. The EIP is held by the NAT gateway (through its SNAT/DNAT
# rules), not bound directly to the ECS.
# ==============================================================================

resource "huaweicloud_vpc_eip" "eip" {
  name          = "litellm-eip"
  charging_mode = "postPaid" # pay-per-use

  publicip {
    type = "5_bgp" # dynamic BGP
  }

  bandwidth {
    name        = "litellm-bw"
    share_type  = "PER" # dedicated bandwidth
    size        = var.bandwidth_size
    charge_mode = "traffic" # billed by traffic
  }
}

# ==============================================================================
# Public NAT gateway: Small spec, pay-per-use
#   - DNAT rules forward the traffic arriving at the EIP to the ECS
#   - The SNAT rule lets the ECS (liteLLM) call the Huawei Cloud MaaS service
# ==============================================================================

resource "huaweicloud_nat_gateway" "nat" {
  name          = "litellm-nat"
  description   = "Public NAT gateway in front of the liteLLM ECS"
  spec          = "1" # Small
  vpc_id        = huaweicloud_vpc.vpc.id
  subnet_id     = huaweicloud_vpc_subnet.subnet.id
  charging_mode = "postPaid" # pay-per-use
}

# SNAT: traffic going from the ECS to the Huawei Cloud MaaS service (and the
# internet in general) leaves through the EIP.
resource "huaweicloud_nat_snat_rule" "maas" {
  nat_gateway_id = huaweicloud_nat_gateway.nat.id
  floating_ip_id = huaweicloud_vpc_eip.eip.id
  subnet_id      = huaweicloud_vpc_subnet.subnet.id
  description    = "SNAT for the ECS traffic to Huawei Cloud MaaS"
}

# ==============================================================================
# ECS: s7n.xlarge.2 (4 vCPUs, 8 GiB), 60 GB system disk, Ubuntu public image,
# password login, pay-per-use. The user_data installs Docker and deploys the
# liteLLM proxy (with its PostgreSQL database, no Prometheus) configured with
# references/config.yaml.
# ==============================================================================

resource "huaweicloud_compute_instance" "litellm" {
  name                        = "litellm-ecs"
  image_id                    = local.selected_image.id
  flavor_id                   = var.ecs_flavor
  availability_zone           = local.availability_zone
  security_group_ids          = [huaweicloud_networking_secgroup.litellm_sg.id]
  system_disk_type            = "SSD"
  system_disk_size            = var.system_disk_size
  admin_pass                  = var.ecs_password
  delete_disks_on_termination = true
  agent_list                  = "ces"      # Cloud Eye monitoring only; HSS disabled
  charging_mode               = "postPaid" # pay-per-use

  network {
    uuid = huaweicloud_vpc_subnet.subnet.id
  }

  tags = {
    app = "LiteLLM"
  }

  user_data = <<-EOT
  #!/bin/bash
  set -e

  # NOTE: when user_data is injected, Cloud-Init ignores the admin_pass of the
  # ECS API, so the login password is (re)applied here.
  echo 'root:${var.ecs_password}' | chpasswd

  LOG="/var/log/litellm-bootstrap.log"
  exec > >(tee -a "$LOG") 2>&1

  echo "[$(date)] LiteLLM bootstrap: start"

  # ---- Install Docker CE (official source) ----
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg openssl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-compose-plugin
  echo "[$(date)] Docker installed: $(docker --version)"

  # ---- Prepare directory ----
  LITELLM_DIR="/opt/litellm"
  mkdir -p "$LITELLM_DIR"

  # ---- Secrets ----
  # MAAS_API_KEY, LITELLM_MASTER_KEY and the Admin UI credentials come from
  # the terraform variables, the database password and the LiteLLM salt key
  # are generated on the ECS.
  MAAS_API_KEY="${var.maas_api_key}"
  MASTER_KEY="${var.litellm_master_key}"
  UI_USERNAME="${var.litellm_ui_username}"
  # The UI password is base64-encoded by terraform and decoded here, so any
  # special character survives the injection without quoting issues.
  UI_PASSWORD="$(printf '%s' '${base64encode(var.litellm_ui_password)}' | base64 -d)"
  DB_PASSWORD="$(openssl rand -hex 24)"
  SALT_KEY="LlmSalt-$(openssl rand -hex 12)"

  # ---- Generate .env (environment variables of the LiteLLM stack) ----
  cat > "$LITELLM_DIR/.env" << ENVEOF
  POSTGRES_PASSWORD=$DB_PASSWORD
  LITELLM_MASTER_KEY=$MASTER_KEY
  LITELLM_SALT_KEY=$SALT_KEY
  DATABASE_URL=postgresql://llmproxy:$DB_PASSWORD@db:5432/litellm
  STORE_MODEL_IN_DB=True
  MAAS_API_KEY=$MAAS_API_KEY
  UI_USERNAME=$UI_USERNAME
  UI_PASSWORD="$UI_PASSWORD"
  ENVEOF
  chmod 600 "$LITELLM_DIR/.env"

  # ---- Generate config.yaml (same configuration as references/config.yaml) ----
  cat > "$LITELLM_DIR/config.yaml" << 'CFGEOF'
  # ============================================================================
  # LiteLLM Proxy Configuration
  # ----------------------------------------------------------------------------
  # Models: GLM-5.1, GLM-5.2, GLM-5.3 via Huawei Cloud MaaS (Model as a Service)
  #
  # Prerequisites:
  #   1. Subscribe to the GLM models in the Huawei Cloud MaaS console
  #      (Model Inference > Real-Time Inference > Built-in Services).
  #   2. Create a MaaS API key in the Huawei Cloud console.
  #   3. Set the API key as an environment variable:
  #        MAAS_API_KEY=<your-maas-api-key>
  #      (Add it to your .env file — a blank entry has been added there for you.)
  #
  # Endpoint (OpenAI-compatible):
  #   https://api-ap-southeast-1.modelarts-maas.com/openai/v1
  # Supported region: CN-Hong Kong  (service endpoint: ap-southeast-1)
  # ============================================================================

  model_list:
    # ===========================================================================
    # GLM-5.3 — Lowest thinking effort (thinking CANNOT be disabled for this model)
    #   Context: 1M | Max input: 1M | Max output: 128K | Max CoT: 128K
    #   Default rate limits: TPM 2,000,000 | RPM 100
    #
    #   GLM-5.3 forces deep thinking on — setting thinking to "disabled" returns
    #   an error. The reasoning_effort parameter controls the depth instead:
    #     "low"  — mild inference   (lowest effort, only supported by GLM-5.3)
    #     "high" — enhanced inference
    #     "max"  — deep inference   (default)
    # ===========================================================================
    - model_name: glm-5.3-low-effort
      litellm_params:
        model: openai/glm-5.3
        api_base: https://api-ap-southeast-1.modelarts-maas.com/openai/v1
        api_key: os.environ/MAAS_API_KEY

        # ── Rate limits (adjust as needed) ──
        tpm: 2000000              # Tokens per minute  (Huawei default: 2,000,000)
        rpm: 100                  # Requests per minute (Huawei default: 100)

        # ── Max output tokens ──
        # NOTE: Do NOT set max_tokens here. OpenCode sends max_completion_tokens
        # in the request body, and having both causes a 400 error from MaaS.
        # The per-request output limit is controlled by limit.output in opencode.jsonc.
        # The model's max capability is declared in model_info.max_output_tokens below.

        # ── Thinking control: lowest possible effort ──
        extra_body:
          reasoning_effort: low   # Lowest thinking effort (thinking is always on for GLM-5.3)

      model_info:
        max_input_tokens: 1048576 # 1M — max input tokens the model accepts
        max_output_tokens: 131072 # 128K — max output tokens the model can produce

    # ===========================================================================
    # GLM-5.3 — Default thinking effort (deep inference)
    #   Context: 1M | Max input: 1M | Max output: 128K | Max CoT: 128K
    #   Default rate limits: TPM 2,000,000 | RPM 100
    # ===========================================================================
    - model_name: glm-5.3
      litellm_params:
        model: openai/glm-5.3
        api_base: https://api-ap-southeast-1.modelarts-maas.com/openai/v1
        api_key: os.environ/MAAS_API_KEY

        # ── Rate limits (adjust as needed) ──
        tpm: 2000000              # Tokens per minute  (Huawei default: 2,000,000)
        rpm: 100                  # Requests per minute (Huawei default: 100)

      model_info:
        max_input_tokens: 1048576 # 1M — max input tokens the model accepts
        max_output_tokens: 131072 # 128K — max output tokens the model can produce

    # ===========================================================================
    # DeepSeek V4.1-Flash-1017
    #   Context: 1M | Max input: 1M | Max output: 384K | Max CoT: 96K
    #   Default rate limits: TPM 2,000,000 | RPM 100
    # ===========================================================================
    - model_name: deepseek-v4.1-flash-1017
      litellm_params:
        model: openai/deepseek-v4.1-flash-1017
        api_base: https://api-ap-southeast-1.modelarts-maas.com/openai/v1
        api_key: os.environ/MAAS_API_KEY

        # ── Rate limits (adjust as needed) ──
        tpm: 2000000              # Tokens per minute  (Huawei default: 2,000,000)
        rpm: 100                  # Requests per minute (Huawei default: 100)

      model_info:
        max_input_tokens: 1048576 # 1M — max input tokens the model accepts
        max_output_tokens: 393216 # 384K — max output tokens the model can produce
        supports_vision: true   # Model supports vision input (images, video, etc.)

    # ===========================================================================
    # DeepSeek V4.1-Flash-1017 - Low Thinking Effort
    #   Context: 1M | Max input: 1M | Max output: 384K | Max CoT: 96K
    #   Default rate limits: TPM 2,000,000 | RPM 100
    # ===========================================================================
    - model_name: deepseek-v4.1-flash-1017-low-effort
      litellm_params:
        model: openai/deepseek-v4.1-flash-1017
        api_base: https://api-ap-southeast-1.modelarts-maas.com/openai/v1
        api_key: os.environ/MAAS_API_KEY

        # ── Rate limits (adjust as needed) ──
        tpm: 2000000              # Tokens per minute  (Huawei default: 2,000,000)
        rpm: 100                  # Requests per minute (Huawei default: 100)
        # ── Thinking control: lowest possible effort ──
        extra_body:
          reasoning_effort: low   # Lowest thinking effort

      model_info:
        max_input_tokens: 1048576 # 1M — max input tokens the model accepts
        max_output_tokens: 393216 # 384K — max output tokens the model can produce
        supports_vision: true   # Model supports vision input (images, video, etc.)

  # ============================================================================
  # LiteLLM module-level settings
  # ============================================================================
  litellm_settings:
    drop_params: True             # Drop unsupported params instead of erroring
                                  # (recommended for OpenAI-compatible endpoints)

  # ============================================================================
  # Router settings
  # ============================================================================
  router_settings:
    enable_pre_call_checks: true  # Reject requests whose input exceeds
                                  # max_input_tokens before calling the API

  # ============================================================================
  # General proxy settings
  # ============================================================================
  general_settings:
    master_key: os.environ/LITELLM_MASTER_KEY
  CFGEOF

  # ---- Generate docker-compose.yaml (LiteLLM + PostgreSQL, no Prometheus) ----
  cat > "$LITELLM_DIR/docker-compose.yaml" << 'COMPOSEEOF'
  services:
    litellm:
      image: ghcr.io/berriai/litellm:main-stable
      container_name: litellm-proxy
      restart: unless-stopped
      ports:
        - "4000:4000/tcp"
      command:
        - "--config=/app/config.yaml"
      environment:
        DATABASE_URL: "postgresql://llmproxy:$${POSTGRES_PASSWORD}@db:5432/litellm"
        STORE_MODEL_IN_DB: "True"
        LITELLM_MASTER_KEY: $${LITELLM_MASTER_KEY}
        LITELLM_SALT_KEY: $${LITELLM_SALT_KEY}
        MAAS_API_KEY: $${MAAS_API_KEY}
      env_file:
        - .env
      volumes:
        - ./config.yaml:/app/config.yaml:ro
      depends_on:
        db:
          condition: service_healthy
      healthcheck:
        test:
          - CMD-SHELL
          - python3 -c "import urllib.request; urllib.request.urlopen('http://localhost:4000/health/liveliness')"
        interval: 30s
        timeout: 10s
        retries: 3
        start_period: 40s

    db:
      image: postgres:16
      container_name: litellm-db
      restart: unless-stopped
      ports:
        - "5432:5432"
      environment:
        POSTGRES_DB: litellm
        POSTGRES_USER: llmproxy
        POSTGRES_PASSWORD: $${POSTGRES_PASSWORD}
      volumes:
        - postgres_data:/var/lib/postgresql/data
      healthcheck:
        test:
          - CMD-SHELL
          - pg_isready -d litellm -U llmproxy
        interval: 5s
        timeout: 5s
        retries: 10

  volumes:
    postgres_data:
      name: litellm_postgres_data
  COMPOSEEOF

  # ---- Deploy with retry ----
  cd "$LITELLM_DIR"
  MAX_RETRIES=5
  COUNT=0
  deploy_ok=0

  echo "[$(date)] Starting docker compose pull & up..."
  until [ $COUNT -ge $MAX_RETRIES ]; do
    docker compose pull 2>&1 && docker compose up -d 2>&1 && deploy_ok=1 && break
    COUNT=$((COUNT+1))
    echo "[$(date)] Retry $COUNT/$MAX_RETRIES in 30s..."
    sleep 30
  done

  if [ $deploy_ok -eq 0 ]; then
    echo "[$(date)] FATAL: deploy failed after $MAX_RETRIES attempts"
    docker compose logs --tail=50 2>&1 || true
    exit 1
  fi

  # ---- Health check ----
  echo "[$(date)] Waiting for services..."
  sleep 15

  for i in $(seq 1 12); do
    HTTP_CODE=$(curl -s -o /dev/null -w "%%{http_code}" --connect-timeout 5 http://localhost:4000/health/liveliness 2>/dev/null || echo "000")
    [ "$HTTP_CODE" = "200" ] && echo "[$(date)] LiteLLM healthy (HTTP 200)" && break
    echo "[$(date)] Waiting... (attempt $i/12, HTTP $HTTP_CODE)"
    sleep 10
  done

  echo "--- Container status ---"
  docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

  echo "[$(date)] LiteLLM bootstrap: done"
  EOT

  # The bootstrap (user_data) needs internet access (apt, docker pull) through
  # the NAT gateway SNAT rule, so the NAT path must exist before the ECS is
  # created. The DNAT rules reference the ECS port and are created after it.
  depends_on = [
    huaweicloud_nat_gateway.nat,
    huaweicloud_nat_snat_rule.maas,
  ]
}

# ==============================================================================
# DNAT rules: the traffic going to the EIP is forwarded to the ECS
# ==============================================================================

# Requests to the EIP on port 4000 reach the liteLLM proxy on the ECS.
resource "huaweicloud_nat_dnat_rule" "litellm" {
  nat_gateway_id        = huaweicloud_nat_gateway.nat.id
  floating_ip_id        = huaweicloud_vpc_eip.eip.id
  port_id               = huaweicloud_compute_instance.litellm.network[0].port
  protocol              = "tcp"
  internal_service_port = 4000
  external_service_port = 4000
  description           = "liteLLM API and Admin UI (TCP 4000)"
}

# SSH to the EIP is forwarded to the ECS (restricted to the allowed source IP
# by the security group).
resource "huaweicloud_nat_dnat_rule" "ssh" {
  nat_gateway_id        = huaweicloud_nat_gateway.nat.id
  floating_ip_id        = huaweicloud_vpc_eip.eip.id
  port_id               = huaweicloud_compute_instance.litellm.network[0].port
  protocol              = "tcp"
  internal_service_port = 22
  external_service_port = 22
  description           = "SSH access to the ECS (TCP 22)"
}
