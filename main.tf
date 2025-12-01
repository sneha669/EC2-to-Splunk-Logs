
# Terraform Block
terraform {
  required_version = "~>1.2"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~>5.0"
    }
  }
}

provider "aws" {
  region  = "us-east-1"
  profile = "default"
}


# VPC

resource "aws_vpc" "newvpc" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags = { Name = "prod-vpc" }
}

resource "aws_subnet" "public_1" {
  vpc_id                  = aws_vpc.newvpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true
  tags = { Name = "public-1" }
}


# Internet Gateway + Route Table
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.newvpc.id
}

resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.newvpc.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
}

resource "aws_route_table_association" "public_a_assoc" {
  subnet_id      = aws_subnet.public_1.id
  route_table_id = aws_route_table.public_rt.id
}


# Security Group

resource "aws_security_group" "ec2_sg" {
  name        = "ec2-web-sg"
  vpc_id      = aws_vpc.newvpc.id
  description = "allow HTTP and SSH"

  ingress {
    description = "HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}


# IAM Role for EC2 CloudWatch Agent

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ec2_role" {
  name               = "ec2_cloudwatch_agent_role_prod"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
}

resource "aws_iam_role_policy_attachment" "ec2_cloudwatch_attach" {
  role       = aws_iam_role.ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_iam_instance_profile" "ec2_instance_profile" {
  name = "ec2-cloudwatch-agent-profile"
  role = aws_iam_role.ec2_role.name
}

# CloudWatch Log Group for EC2
resource "aws_cloudwatch_log_group" "nginx_logs" {
  name              = "nginx-logs"
  retention_in_days = 30
}

# EC2 Instance (Nginx + CloudWatch Agent)
resource "aws_instance" "splunk_web_instance" {
  ami                    = "ami-0f00d706c4a80fd93"
  instance_type          = "c7i-flex.large"
  key_name               = "web-key"
  subnet_id              = aws_subnet.public_1.id
  iam_instance_profile   = aws_iam_instance_profile.ec2_instance_profile.name
  associate_public_ip_address = true
  vpc_security_group_ids = [aws_security_group.ec2_sg.id]

  root_block_device {
    volume_size = 50
    volume_type = "gp3"
  }

  user_data = <<-EOF
#!/bin/bash
yum update -y
dnf install nginx -y
systemctl start nginx
systemctl enable nginx

# Create Hello World page
cat <<'HTML' > /usr/share/nginx/html/index.html
<!DOCTYPE html>
<html>
<head>
  <meta charset="UTF-8" />
  <title>Hello World</title>
</head>
<body>
  <h1 style="text-align:center; margin-top: 50px;">
    Hello World from Terraform!
  </h1>
  <p style="text-align:center;">
    This page is deployed on my EC2 instance.
  </p>
</body>
</html>
HTML

# Configure CloudWatch Agent for NGINX Logs
yum install -y amazon-cloudwatch-agent

cat <<'CW' > /opt/aws/amazon-cloudwatch-agent/etc/nginx-cw.json
{
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {
            "file_path": "/var/log/nginx/access.log",
            "log_group_name": "nginx-logs",
            "log_stream_name": "access.log"
          },
          {
            "file_path": "/var/log/nginx/error.log",
            "log_group_name": "nginx-logs",
            "log_stream_name": "error.log"
          }
        ]
      }
    }
  }
}
CW

/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
  -a start \
  -m ec2 \
  -c file:/opt/aws/amazon-cloudwatch-agent/etc/nginx-cw.json

systemctl restart nginx
EOF

  tags = {
    Name = "splunk-web-ec2"
  }
}



# IAM Role for Lambda

resource "aws_iam_role" "lambda_role1" {
  name = "lambda_role_splunk"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
       Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = {
        Service = "lambda.amazonaws.com"
      }

    }]
  })
}

resource "aws_iam_role_policy" "name" {
  name = "lambda-cloud-policy"
  role = aws_iam_role.lambda_role1.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Effect   = "Allow"
        Resource = "arn:aws:logs:*:*:*"
      }
    ]
  })

}

resource "aws_iam_role_policy_attachment" "lambdaexecution" {
  role       = aws_iam_role.lambda_role1.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}



# Lambda Archive

data "archive_file" "lambda_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda/lambda.py"
  output_path = "${path.module}/lambda.zip"
}


# Lambda - Sending Logs to Splunk

resource "aws_lambda_function" "splunk_lambda" {
  function_name = "lambda-to-splunk"
  role          = aws_iam_role.lambda_role1.arn
  handler       = "lambda_function.lambda_handler"
  runtime       = "python3.11"
  filename      = data.archive_file.lambda_zip.output_path
  timeout       = 30

  environment {
    variables = {
      SPLUNK_HEC_URL   = "https://44.223.107.107:8088/services/collector/event"
      SPLUNK_HEC_TOKEN = " 382c3aa0-317a-42cf-b160-31b6682e880b"
    }
  }
}

resource "aws_lambda_permission" "allow_cw_logs" {
  statement_id  = "AllowCWInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.splunk_lambda.function_name
  principal     = "logs.us-east-1.amazonaws.com"
  source_arn    = "${aws_cloudwatch_log_group.nginx_logs.arn}:*"
}


# CloudWatch to Lambda Subscription

resource "aws_cloudwatch_log_subscription_filter" "send_to_splunk" {
  name            = "logs-to-splunk"
  log_group_name  = aws_cloudwatch_log_group.nginx_logs.name
  filter_pattern  = ""
  destination_arn = aws_lambda_function.splunk_lambda.arn

  depends_on = [
    aws_lambda_permission.allow_cw_logs
  ]
}
