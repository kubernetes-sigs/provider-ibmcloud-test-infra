data "ibm_is_image" "node_image" {
  name = var.node_image
}

data "ibm_is_ssh_key" "ssh_key" {
  count = var.vpc_ephemeral_ssh ? 0 : 1
  name  = var.vpc_ssh_key
}

# Only the companion public key is registered. Terraform owns its lifetime.
resource "ibm_is_ssh_key" "job" {
  count          = var.vpc_ephemeral_ssh ? 1 : 0
  name           = "ci-job-${substr(sha256(local.job_public_key), 0, 24)}"
  public_key     = local.job_public_key
  type           = "ed25519"
  resource_group = var.vpc_resource_group

  lifecycle {
    precondition {
      condition     = var.vpc_ssh_key == "" && var.vpc_resource_group != "" && can(regex("^ssh-ed25519 [A-Za-z0-9+/=]+( [^\n]*)?$", local.job_public_key))
      error_message = "A temporary SSH registration requires a test resource group and an Ed25519 public key."
    }
  }
}

locals {
  job_public_key = var.vpc_ephemeral_ssh ? nonsensitive(trimspace(file("${var.ssh_private_key}.pub"))) : ""
  ssh_key_id     = var.vpc_ephemeral_ssh ? ibm_is_ssh_key.job[0].id : data.ibm_is_ssh_key.ssh_key[0].id
  ssh_public_key = var.vpc_ephemeral_ssh ? local.job_public_key : data.ibm_is_ssh_key.ssh_key[0].public_key
}

module "vpc" {
  source         = "./vpc-instance"
  vpc_name       = var.vpc_name
  cluster_name   = var.cluster_name
  zone           = var.vpc_zone
  resource_group = var.vpc_resource_group
}

locals {
  vpc_id            = module.vpc.vpc_id
  subnet_id         = module.vpc.subnet_id
  security_group_id = module.vpc.security_group_id
}

resource "ibm_is_instance_template" "node_template" {
  name           = "${var.cluster_name}-node-template"
  image          = data.ibm_is_image.node_image.id
  profile        = var.node_profile
  vpc            = local.vpc_id
  zone           = var.vpc_zone
  resource_group = var.vpc_resource_group
  keys           = [local.ssh_key_id]

  primary_network_interface {
    subnet          = local.subnet_id
    security_groups = [local.security_group_id]
  }

  user_data = <<-EOT
#cloud-config
users:
  - default
  - name: k8s-admin
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: [sudo]
    ssh_authorized_keys:
      - ${local.ssh_public_key}
runcmd:
  - |
    # Ensure k8s-admin SSH dir has correct permissions
    mkdir -p /home/k8s-admin/.ssh
    chown -R k8s-admin:k8s-admin /home/k8s-admin/.ssh
    chmod 700 /home/k8s-admin/.ssh
    chmod 600 /home/k8s-admin/.ssh/authorized_keys
EOT
}

module "master" {
  source                    = "./node"
  node_name                 = "${var.cluster_name}-master"
  node_instance_template_id = ibm_is_instance_template.node_template.id
  resource_group            = var.vpc_resource_group
  subnet_id                 = local.subnet_id
  security_group_id         = local.security_group_id
}

module "workers" {
  source                    = "./node"
  count                     = var.workers_count
  node_name                 = "${var.cluster_name}-worker-${count.index}"
  node_instance_template_id = ibm_is_instance_template.node_template.id
  resource_group            = var.vpc_resource_group
  subnet_id                 = local.subnet_id
  security_group_id         = local.security_group_id
}

resource "null_resource" "wait-for-master-completes" {
  depends_on = [module.master]

  # First wait for cloud-init to complete using root user (still available during boot)
  provisioner "local-exec" {
    command = <<-EOT
      max_attempts=60
      attempt=0
      success=0
      # Try k8s-admin first (root SSH is disabled on new IBM Cloud VPC-VSIs).
      # Fallback to root for older images that still have root SSH enabled.
      while [ $attempt -lt $max_attempts ]; do
        for user in "k8s-admin" "root"; do
          cmd_prefix=$([ "$user" = "root" ] && echo "" || echo "sudo")
          if ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 \
                 -i ${var.ssh_private_key} "$user"@${module.master.public_ip} \
                 "$cmd_prefix cloud-init status --wait" 2>/dev/null; then
            echo "Cloud-init completed on master (via $user)"
            success=1
            break
          fi
        done
        [ $success -eq 1 ] && break
        attempt=$((attempt + 1))
        echo "Waiting for cloud-init on master (attempt $attempt/$max_attempts)..."
        sleep 10
      done
      if [ $success -ne 1 ]; then
        echo "ERROR: Timed out waiting for cloud-init on master"
        exit 1
      fi
    EOT
  }

  # Then verify k8s-admin user is accessible
  connection {
    type        = "ssh"
    user        = "k8s-admin"
    host        = module.master.public_ip
    private_key = file(var.ssh_private_key)
    timeout     = "5m"
  }
  provisioner "remote-exec" {
    inline = [
      "echo 'k8s-admin user is ready on master'"
    ]
  }
}

resource "null_resource" "wait-for-workers-completes" {
  count      = var.workers_count
  depends_on = [module.workers]

  # First wait for cloud-init to complete using root user (still available during boot)
  provisioner "local-exec" {
    command = <<-EOT
      max_attempts=60
      attempt=0
      success=0
      worker_ip="${module.workers[count.index].public_ip}"
      worker_index="${count.index}"
      ssh_key="${var.ssh_private_key}"

      # Try k8s-admin first (root SSH is disabled on new IBM Cloud VPC-VSIs).
      # Fallback to root for older images that still have root SSH enabled.
      while [ $attempt -lt $max_attempts ]; do
        for user in "k8s-admin" "root"; do
          cmd_prefix=$([ "$user" = "root" ] && echo "" || echo "sudo")
          if ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 \
                 -i "$ssh_key" "$user"@"$worker_ip" \
                 "$cmd_prefix cloud-init status --wait" 2>/dev/null; then
            echo "Cloud-init completed on worker $worker_index (via $user)"
            success=1
            break
          fi
        done
        [ $success -eq 1 ] && break
        attempt=$((attempt + 1))
        echo "Waiting for cloud-init on worker $worker_index (attempt $attempt/$max_attempts)..."
        sleep 10
      done
      if [ $success -ne 1 ]; then
        echo "ERROR: Timed out waiting for cloud-init on worker $worker_index"
        exit 1
      fi
    EOT
  }

  # Then verify k8s-admin user is accessible
  connection {
    type        = "ssh"
    user        = "k8s-admin"
    host        = module.workers[count.index].public_ip
    private_key = file(var.ssh_private_key)
    timeout     = "5m"
  }
  provisioner "remote-exec" {
    inline = [
      "echo 'k8s-admin user is ready on worker ${count.index}'"
    ]
  }
}
