terraform {
  required_version = ">= 1.5.0"

  required_providers {
    huaweicloud = {
      # Official HuaweiCloud provider. The same provider is also published on
      # Huawei's own registry as "huawei.com/provider/huaweicloud" - swap the
      # source below if your network only reaches Huawei's registry.
      source  = "huaweicloud/huaweicloud"
      version = ">= 1.60.0"
    }
  }
}

provider "huaweicloud" {
  # Authentication is taken from the environment variables that are already
  # configured (HW_ACCESS_KEY / HW_SECRET_KEY).
  region = "la-north-2"

  endpoints = {
    bss = "bss-intl.myhuaweicloud.com"
  }
}
