#!/bin/bash
set -euo pipefail


PROJECT="plexiform-notch-478320-v6"
REGION1="us-central1"
REGION2="us-east1"
ZONE1="us-central1-a"
ZONE2="us-east1-b"
VPC_NAME="prod-vpc"

 Public IP for local host for SSH to bastion
MY_IP="105.112.24.36/32"


gcloud config set project "${PROJECT}"
echo "Project set to ${PROJECT}"

# 1) Create VPC in custom subnet mode
echo "Creating VPC ${VPC_NAME}..."
gcloud compute networks create "${VPC_NAME}" --subnet-mode=custom

# 2) Create subnets (public, app, db) in two regions
echo "Creating subnets..."
gcloud compute networks subnets create public-${REGION1} \
  --network="${VPC_NAME}" --region="${REGION1}" --range=10.0.1.0/24

gcloud compute networks subnets create public-${REGION2} \
  --network="${VPC_NAME}" --region="${REGION2}" --range=10.0.2.0/24

gcloud compute networks subnets create app-${REGION1} \
  --network="${VPC_NAME}" --region="${REGION1}" --range=10.0.3.0/24

gcloud compute networks subnets create app-${REGION2} \
  --network="${VPC_NAME}" --region="${REGION2}" --range=10.0.4.0/24

gcloud compute networks subnets create db-${REGION1} \
  --network="${VPC_NAME}" --region="${REGION1}" --range=10.0.5.0/24

gcloud compute networks subnets create db-${REGION2} \
  --network="${VPC_NAME}" --region="${REGION2}" --range=10.0.6.0/24


# 3) To Create firewall rules (least privilege)
echo "Creating firewall rules..."

# Allow SSH to bastion tag from YOUR IP only
gcloud compute firewall-rules create allow-ssh-bastion \
  --network="${VPC_NAME}" --allow=tcp:22 \
  --target-tags=bastion --source-ranges="${MY_IP}" \
  --description="Allow SSH to bastion only from your IP"

# Allow health checks and HTTP from load balancer to app servers
gcloud compute firewall-rules create allow-lb-to-app \
  --network="${VPC_NAME}" --allow=tcp:80 \
  --target-tags=app-server \
  --source-ranges=130.211.0.0/22,35.191.0.0/16 \
  --description="Allow LB / health-checks to app servers"

# Allow app → db (Postgres 5432)
gcloud compute firewall-rules create allow-app-to-db \
  --network="${VPC_NAME}" --allow=tcp:5432 \
  --target-tags=db-server \
  --source-ranges=10.0.0.0/16 \
  --description="Allow app servers to reach DB over Postgres"

# Allow internal communication (VPC internal traffic)
gcloud compute firewall-rules create allow-internal \
  --network="${VPC_NAME}" --allow=tcp,udp,icmp \
  --source-ranges=10.0.0.0/16 \
  --description="Allow internal VPC communication"


# 4) Create Bastion host (public subnet) with external IP
echo "Creating bastion VM..."
gcloud compute instances create bastion-1 \
  --project="${PROJECT}" --zone="${ZONE1}" \
  --machine-type=e2-micro \
  --subnet=public-${REGION1} \
  --tags=bastion \
  --image-family=debian-11 --image-project=debian-cloud \
  --scopes=https://www.googleapis.com/auth/cloud-platform


# 5) Create instance template for app servers (private)
echo "Creating instance template (app-template)..."
gcloud compute instance-templates create app-template \
  --machine-type=e2-medium \
  --network="${VPC_NAME}" \
  --subnet=app-${REGION1} \
  --no-address \
  --tags=app-server \
  --image-family=debian-11 --image-project=debian-cloud \
  --metadata=startup-script='#!/bin/bash
apt-get update
apt-get install -y nginx
echo "App server $(hostname) - private" | sudo tee /var/www/html/index.html
systemctl enable nginx
systemctl start nginx'


# 6) Create managed instance group for app servers
echo "Creating managed instance group (MIG)..."
gcloud compute.instance-groups.managed create app-mig \
  --base-instance-name=app-server \
  --size=2 \
  --template=app-template \
  --zone="${ZONE1}"


# 7) Create health check, backend service, LB, and forwarding rule
echo "Creating health check and backend service..."
gcloud compute health-checks create http hc-http --port 80

gcloud compute backend-services create app-backend \
  --protocol=HTTP --health-checks=hc-http --global

gcloud compute backend-services add-backend app-backend \
  --instance-group=app-mig --instance-group-zone="${ZONE1}" --global

gcloud compute url-maps create web-map --default-service=app-backend
gcloud compute target-http-proxies create http-proxy --url-map=web-map
gcloud compute forwarding-rules create http-content-rule \
  --global --target-http-proxy=http-proxy --ports=80


# 8) Create Cloud Router + Cloud NAT
echo "Creating Cloud Router and NAT..."
gcloud compute routers create nat-router-${REGION1} \
  --network="${VPC_NAME}" --region="${REGION1}"

gcloud compute routers.nats.create nat-gateway-${REGION1} \
  --router=nat-router-${REGION1} \
  --region="${REGION1}" \
  --nat-all-subnet-ip-ranges \
  --auto-allocate-nat-external-ips


# 9) Create Cloud SQL (Postgres) with private IP
echo "Creating Cloud SQL instance (Postgres)..."
gcloud sql instances create prod-sql \
  --database-version=POSTGRES_15 \
  --tier=db-f1-micro \
  --region="${REGION1}" \
  --network="projects/${PROJECT}/global/networks/${VPC_NAME}"


# 10) Enable VPC Flow Logs
echo "Enabling VPC Flow Logs on app-${REGION1}..."
gcloud compute networks subnets update app-${REGION1} \
  --region="${REGION1}" --enable-flow-logs


