terraform {
  backend "s3" {
    bucket       = "s3-tfstate-shokun-practice"
    key          = "bootstrap/terraform.tfstate"
    region       = "ap-southeast-1"
    use_lockfile = true
  }
}