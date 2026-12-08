variable "region" {
  description = "AWS region (must match the eksctl cluster region)"
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "Name of the EKS cluster created by eksctl"
  type        = string
  default     = "nexusdrive-cluster"
}

variable "project" {
  description = "Prefix used for naming/tagging resources"
  type        = string
  default     = "nexusdrive"
}

# ---------------- RDS ----------------
variable "db_engine" {
  description = "postgres or mysql"
  type        = string
  default     = "postgres"
  validation {
    condition     = contains(["postgres", "mysql"], var.db_engine)
    error_message = "db_engine must be postgres or mysql."
  }
}

variable "db_engine_version" {
  description = "Engine version. null = AWS default for the engine"
  type        = string
  default     = null
}

variable "db_instance_class" {
  type    = string
  default = "db.t3.medium"
}

variable "db_allocated_storage" {
  type    = number
  default = 20
}

variable "db_max_allocated_storage" {
  description = "Storage autoscaling upper limit (GB)"
  type        = number
  default     = 100
}

variable "db_name" {
  type    = string
  default = "nexusdrive"
}

variable "db_username" {
  type    = string
  default = "nexusdrive"
}

variable "deletion_protection" {
  description = "Set true in production"
  type        = bool
  default     = false
}

variable "skip_final_snapshot" {
  description = "Set false in production so a snapshot is taken on destroy"
  type        = bool
  default     = true
}
