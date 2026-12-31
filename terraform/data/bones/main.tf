# Réseau libvirt avec la configuration du DNS pour les VMs. Pour
# l'accès depuis la machine, on peut soit configurer un dnsmasq et
# modifier son /etc/resolv.conf, soit ajouter des entrées dans
# /etc/hosts
resource "libvirt_network" "network" {
  name      = var.net_name
  autostart = true

  domain = {
    name = var.dns_domain
  }

  forward = {
    mode = "nat"
    nat = {
      addresses = [{
        start = cidrhost(var.net_cidr, 2)
        end   = cidrhost(var.net_cidr, -2)
      }]
    }
  }

  ips = [{
    address = cidrhost(var.net_cidr, 1)
    prefix  = tonumber(split("/", var.net_cidr)[1])
  }]

  # Pas de dhcp: aucune plage n'est définie, le DHCP est désactivé.
  dns = {
    enable = "yes"
    host = [
      for name, vm in var.vms : {
        hostnames = [{
          hostname = "${name}.${var.dns_domain}"
        }]
        ip = vm.ip
      }
    ]
  }
}

# distrib-base.qcow2 must exist in the storage pool
resource "libvirt_volume" "os_volume" {
  name = "os_volume-${each.key}.${var.dns_domain}.qcow2"
  pool = var.storage_pool

  # La capacité du volume doit correspondre à celle de l'image de base
  # dont il est dérivé (backing store). La valeur est fournie par le code
  # Go de carcass, qui lit la capacité réelle de l'image de base dans le
  # pool de stockage.
  capacity      = var.distrib_capacity[each.value.distrib]
  capacity_unit = "bytes"

  # Clone de l'image de base du pool (backing store qcow2)
  backing_store = {
    path   = "${each.value.distrib}-base.qcow2"
    format = {
      type = "qcow2"
    }
  }

  target = {
    format = {
      type = "qcow2"
    }
  }

  for_each = var.vms
}

resource "libvirt_volume" "data_volume" {
  name = "data_volume-${each.key}.${var.dns_domain}.qcow2"
  pool = var.storage_pool

  capacity = each.value.data_size

  target = {
    format = {
      type = "qcow2"
    }
  }

  for_each = var.vms
}


# Cloud Init
data "template_file" "ci_user_data" {
  template = file("${path.module}/cloud_init_user_data")
  vars = {
    username   = var.user_name
    ssh_pubkey = var.user_pubkey
  }
}

data "template_file" "ci_meta_data" {
  template = file("${path.module}/cloud_init_meta_data")
  vars = {
    hostname = "${each.key}.${var.dns_domain}"
  }
  for_each = var.vms
}

data "template_file" "ci_network_config" {
  template = file("${path.module}/cloud_init_network_config")
  vars = {
    ip     = each.value.ip
    gw     = cidrhost(var.net_cidr, 1)
    domain = var.dns_domain
    iface  = each.value.iface
  }
  for_each = var.vms
}

resource "libvirt_cloudinit_disk" "ci_disk" {
  name = "cloud_init-${each.key}.${var.dns_domain}.iso"

  user_data      = data.template_file.ci_user_data.rendered
  meta_data      = data.template_file.ci_meta_data[each.key].rendered
  network_config = data.template_file.ci_network_config[each.key].rendered

  for_each = var.vms
}

resource "libvirt_domain" "kvm" {
  name    = "${each.key}.${var.dns_domain}"
  memory  = each.value.memory
  memory_unit   = "MiB"
  vcpu    = each.value.vcpu
  type    = "kvm"
  running = true

  os = {
    type = "hvm"
  }

  devices = {
    # Disque système (vda, bus virtio)
    disks = [
      {
        device = "disk"
        target = {
          dev = "vda"
          bus = "virtio"
        }
        source = {
          volume = {
            pool   = var.storage_pool
            volume = libvirt_volume.os_volume[each.key].name
          }
        }
        driver = {
          name = "qemu"
          type = "qcow2"
        }
      },
      # Disque de données (vdb, bus virtio)
      {
        device = "disk"
        target = {
          dev = "vdb"
          bus = "virtio"
        }
        source = {
          volume = {
            pool   = var.storage_pool
            volume = libvirt_volume.data_volume[each.key].name
          }
        }
        driver = {
          name = "qemu"
          type = "qcow2"
        }
      },
      # CD-ROM cloud-init (sda, bus sata: ne décale pas vda/vdb)
      {
        device    = "cdrom"
        read_only = true
        target = {
          dev = "sda"
          bus = "sata"
        }
        source = {
          file = {
            file = libvirt_cloudinit_disk.ci_disk[each.key].path
          }
        }
      },
    ]

    interfaces = [
      {
        model = {
          type = "virtio"
        }
        source = {
          network = {
            network = var.net_name
          }
        }
      },
    ]

    # Affichage graphique: serveur VNC pour accéder à la console de la
    # VM depuis virt-manager. Écoute sur la boucle locale de l'hyperviseur,
    # port choisi automatiquement par libvirt: virt-manager se connecte
    # directement en tant que client local.
    graphics = [
      {
        vnc = {
          auto_port = true
          listen    = "127.0.0.1"
        }
      },
    ]
  }

  for_each = var.vms
}

terraform {
  required_version = ">= 1.0"
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "~> 0.9.9"
    }
    template = {
      source  = "hashicorp/template"
      version = "~> 2.1.2"
    }
  }
}
