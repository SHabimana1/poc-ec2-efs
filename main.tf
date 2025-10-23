# Define the AWS Provider and Region
provider "aws" {
  region = "us-east-1" # Explicitly setting the region
}
# ------------------------------------------------------------------------------
# VARIABLES & EXPLICIT AZ SELECTION
# ------------------------------------------------------------------------------
variable "key_name" {
  description = "The name of your existing AWS SSH Key Pair"
  type        = string
  default     = "ec2-keypair" # <--- UPDATE THIS
}
# Explicitly define the target AZs
locals {
  az_a = "us-east-1a"
  az_b = "us-east-1b"
}
# ------------------------------------------------------------------------------
# NETWORKING (VPC, Subnets, Gateway)
# ------------------------------------------------------------------------------
resource "aws_vpc" "poc_vpc" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags = {
    Name = "EFS-Shared-POC-VPC"
  }
}
# Subnet 1 in us-east-1a
resource "aws_subnet" "subnet_a" {
  vpc_id                  = aws_vpc.poc_vpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = local.az_a
  map_public_ip_on_launch = true
  tags = {
    Name = "POC-Subnet-A-us-east-1a"
  }
}
# Subnet 2 in us-east-1b
resource "aws_subnet" "subnet_b" {
  vpc_id                  = aws_vpc.poc_vpc.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = local.az_b
  map_public_ip_on_launch = true
  tags = {
    Name = "POC-Subnet-B-us-east-1b"
  }
}
# Internet Gateway and Route Table (standard configuration)
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.poc_vpc.id
  tags = { Name = "POC-IGW" }
}
resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.poc_vpc.id
  route { 
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id 
    }
}
resource "aws_route_table_association" "rta_a" {
  subnet_id      = aws_subnet.subnet_a.id
  route_table_id = aws_route_table.public_rt.id
}
resource "aws_route_table_association" "rta_b" {
  subnet_id      = aws_subnet.subnet_b.id
  route_table_id = aws_route_table.public_rt.id
}
# ------------------------------------------------------------------------------
# SECURITY GROUPS (SG)
# ------------------------------------------------------------------------------
# SG for EC2 Instances (allowing SSH and All Outbound for simplicity)
resource "aws_security_group" "ec2_sg" {
  vpc_id = aws_vpc.poc_vpc.id
  name   = "poc-ec2-sg"
  # Corrected Ingress: SSH
  ingress { 
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"] 
  }
  
  # Corrected Egress: Allow all outbound
  egress { 
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"] 
  }
}
# SG for EFS (Allowing NFS traffic ONLY from the EC2 SG)
resource "aws_security_group" "efs_sg" {
  vpc_id = aws_vpc.poc_vpc.id
  name   = "poc-efs-sg"
  # Ingress: Allow NFS (Port 2049) traffic from the EC2 Security Group
  ingress {
    from_port       = 2049
    to_port         = 2049
    protocol        = "tcp"
    security_groups = [aws_security_group.ec2_sg.id] # Source: EC2 SG ID
  }
}
# ------------------------------------------------------------------------------
# ELASTIC FILE SYSTEM (EFS)
# ------------------------------------------------------------------------------
resource "aws_efs_file_system" "shared_fs" {
  creation_token   = "efs-shared-poc"
  performance_mode = "generalPurpose"
  throughput_mode  = "bursting"
  encrypted        = true
  tags = { Name = "Shared-EFS-POC" }
}
# Mount Target in AZ A (us-east-1a)
resource "aws_efs_mount_target" "mt_a" {
  file_system_id  = aws_efs_file_system.shared_fs.id
  subnet_id       = aws_subnet.subnet_a.id
  security_groups = [aws_security_group.efs_sg.id]
}
# Mount Target in AZ B (us-east-1b)
resource "aws_efs_mount_target" "mt_b" {
  file_system_id  = aws_efs_file_system.shared_fs.id
  subnet_id       = aws_subnet.subnet_b.id
  security_groups = [aws_security_group.efs_sg.id]
}
# ------------------------------------------------------------------------------
# EC2 INSTANCES (WITH EFS AUTO-MOUNT)
# ------------------------------------------------------------------------------
# Data Source for Amazon Linux 2 AMI
data "aws_ami" "amazon_linux_2" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["amzn2-ami-hvm-*-x86_64-gp2"]
  }
}
# Template for User Data Script to install NFS client and mount EFS
# FIX: Uses the required double-escape syntax ($$) for template variables 
# to resolve "Invalid reference" error with the deprecated data source.
data "template_file" "efs_mount_script" {
  template = <<-EOF
    #!/bin/bash
    # Install NFS client and utilities
    sudo yum update -y
    sudo yum install -y amazon-efs-utils nfs-utils
    
    # Create the mount directory
    sudo mkdir -p /mnt/efs-demo
    
    # Mount EFS using the EFS helper
    EFS_DNS="$${efs_dns_name}" # Double-escape for template variable
    MOUNT_POINT="/mnt/efs-demo"
    
    # Add mount command to fstab for persistence across reboots
    # Single escape for Bash variables
    echo "\$EFS_DNS:/ \$MOUNT_POINT efs defaults,_netdev 0 0" | sudo tee -a /etc/fstab
    
    # Mount it now
    sudo mount -a -t efs defaults,_netdev 0 0
    
    # Set permissions for easy POC access
    sudo chmod 777 /mnt/efs-demo
    
    # Create a unique file to verify access later
    echo "Hello from \$(hostname) in \$(curl -s http://169.254.169.254/latest/meta-data/placement/availability-zone)" | sudo tee /mnt/efs-demo/startup_log_\$(hostname).txt
    EOF
  # Pass the EFS DNS name into the template here
  vars = {
    efs_dns_name = aws_efs_file_system.shared_fs.dns_name
  }
}
# EC2 Instance 1 in us-east-1a
resource "aws_instance" "poc_instance_a" {
  ami               = data.aws_ami.amazon_linux_2.id
  instance_type     = "t3.micro"
  subnet_id         = aws_subnet.subnet_a.id
  security_groups   = [aws_security_group.ec2_sg.id]
  key_name          = var.key_name
  user_data         = data.template_file.efs_mount_script.rendered
  availability_zone = local.az_a
  tags = {
    Name = "EFS-POC-Instance-A"
    AZ   = local.az_a
  }
  depends_on = [aws_efs_mount_target.mt_a]
}
# EC2 Instance 2 in us-east-1b
resource "aws_instance" "poc_instance_b" {
  ami               = data.aws_ami.amazon_linux_2.id
  instance_type     = "t3.micro"
  subnet_id         = aws_subnet.subnet_b.id
  security_groups   = [aws_security_group.ec2_sg.id]
  key_name          = var.key_name
  user_data         = data.template_file.efs_mount_script.rendered
  availability_zone = local.az_b
  tags = {
    Name = "EFS-POC-Instance-B"
    AZ   = local.az_b
  }
  depends_on = [aws_efs_mount_target.mt_b]
}
# ------------------------------------------------------------------------------
# OUTPUTS
# ------------------------------------------------------------------------------
output "instance_a_public_ip" {
  description = "Public IP address of the EC2 instance in us-east-1a"
  value       = aws_instance.poc_instance_a.public_ip
}
output "instance_b_public_ip" {
  description = "Public IP address of the EC2 instance in us-east-1b"
  value       = aws_instance.poc_instance_b.public_ip

}

// To mount the volume (EFS) to EC2s we need to perform following: in ec2 one, mkdir efs and run the command: sudo mount -t efs -o tls fs-01b1408d9fc3f4743:/ efs
// for the ec2 two, we mkdir shared-efs and run the same command sudo mount -t efs -o tls fs-01b1408d9fc3f4743:/ shared-efs
// we run the df -h command to check if the volume is mounted.check 
// we touch file in ec2 one and check if the same file is shared in the second ec2
  
