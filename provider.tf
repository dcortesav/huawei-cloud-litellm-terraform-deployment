terraform {
  required_version = ">= 1.5.0"

  required_providers {
    huaweicloud = {
      source  = "huaweicloud/huaweicloud"
      version = ">= 1.60.0"
    }
  }
}

provider "huaweicloud" {
  # Authentication is taken from the environment variables
  # HW_ACCESS_KEY / HW_SECRET_KEY
  region = "la-north-2"

  endpoints = {
    bss = "bss-intl.myhuaweicloud.com"
  }
}