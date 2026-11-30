# Containerized API on AWS with Terraform & CI/CD

A portfolio project that deploys a containerized Node.js/TypeScript REST API to AWS using **Terraform** and **GitHub Actions**.

The focus is the infrastructure and delivery pipeline, not the application. The app is the open-source [RealWorld](https://github.com/gothinkster/realworld) TypeScript/Express backend (see [Credits](#credits)). I wrote the Terraform, Dockerfile, EC2 bootstrap script, and CI/CD workflows, and made a small app change to support TLS connections to RDS.

**Stack:** AWS (VPC, EC2, Auto Scaling, ALB, RDS PostgreSQL, ECR, IAM, SSM, CloudTrail) · Terraform · Docker · GitHub Actions · OIDC

## Architecture

```mermaid
flowchart LR
    user([Client]) -->|HTTP :80| alb

    subgraph vpc["VPC 10.0.0.0/16 (ap-southeast-1, 2 AZs)"]
        subgraph pub["Public subnets"]
            alb[Application Load Balancer]
            nat[NAT Gateway]
        end
        subgraph priv["Private subnets"]
            asg[EC2 Auto Scaling Group<br/>Docker container :4000]
            rds[(RDS PostgreSQL 16)]
        end
    end

    alb -->|:4000| asg
    asg -->|:5432 TLS| rds
    asg -->|HTTPS via NAT| ecr[(Amazon ECR)]
    nat --- igw[Internet Gateway]
```

| Layer | What it does |
| --- | --- |
| **Network** | VPC across 2 AZs with public and private subnets. Public route tables go to an Internet Gateway; private route tables go out through a NAT Gateway. |
| **Load balancing** | Internet-facing ALB in the public subnets. Health check on `/health`. |
| **Compute** | Launch template (Amazon Linux 2023, t3.micro) and an Auto Scaling Group in the private subnets that uses ELB health checks. On boot, `user_data.sh` installs Docker, logs in to ECR with the instance role, pulls the image, and runs it as a `systemd` service. |
| **Database** | Private RDS PostgreSQL 16 that only accepts connections from the EC2 security group. The app connects over TLS because RDS enforces SSL. |
| **Registry** | ECR repository for the app image. Images are tagged with the commit SHA and with `latest`. |
| **State** | Terraform remote state in S3 with native S3 state locking (`use_lockfile`). |

### Security design

- **Chained security groups:** internet → ALB (`:80`) → EC2 (`:4000`, only from the ALB SG) → RDS (`:5432`, only from the EC2 SG). Egress rules are explicit.
- **No public IPs** on the app or database tiers. Instances reach ECR through the NAT Gateway.
- **No SSH and no bastion host.** Shell access goes through **SSM Session Manager**.
- **Instance role** grants only ECR read access and SSM core permissions.
- **Non-root, multi-stage Docker image** (`node:22-alpine`, `USER node`).
- **Keyless CI:** GitHub Actions authenticates to AWS with **OIDC**, so no long-lived access keys are stored in GitHub (see below).
- Secrets such as the DB password are passed in as sensitive Terraform variables and never committed to Git.

## CI/CD

```mermaid
flowchart LR
    pr[Pull request] --> plan[terraform fmt / validate / plan]
    plan --> merge[Merge to master]
    merge -->|terraform/** changed| approve{{Manual approval<br/>'production' environment}}
    approve --> apply[terraform apply]
    merge -->|app code changed| test[npm test]
    test --> build[Build & push image to ECR<br/>tags: commit SHA, latest]
    build --> refresh[ASG instance refresh<br/>launch new, then terminate old]
```

| Workflow | Trigger | Steps |
| --- | --- | --- |
| [`terraform-plan.yml`](.github/workflows/terraform-plan.yml) | PR to `master` that touches `terraform/**` or Terraform workflows | `fmt -check`, `init`, `validate`, `plan` |
| [`terraform-apply.yml`](.github/workflows/terraform-apply.yml) | Push to `master` that touches `terraform/**` | Waits for reviewer approval on the `production` environment, then runs `apply` |
| [`build-deploy.yml`](.github/workflows/build-deploy.yml) | Push to `master` that touches app code, or a manual run | Test, build, push to ECR, then start an instance refresh (`MinHealthyPercentage: 100`) |

### Keyless authentication with OIDC

The workflows assume an IAM role through GitHub's OIDC provider. Each run gets temporary credentials, and no access keys are stored as GitHub secrets.

- The OIDC provider and the CI role live in a separate Terraform stack, [`bootstrap/`](bootstrap/), with its own state file. Running `terraform destroy` on the main stack can therefore never delete the role that CI uses.
- The role's trust policy only accepts tokens whose `aud` is `sts.amazonaws.com` and whose `sub` matches **this repository**. The `sub` match uses GitHub's immutable owner and repo IDs, so a deleted repo that someone re-creates under the same name cannot assume the role.

## Repository layout

```
terraform/          Main infrastructure stack (VPC, ALB, ASG, RDS, ECR, IAM, ...)
  user_data.sh      EC2 bootstrap script: Docker, ECR login, systemd service
bootstrap/          One-time stack: GitHub OIDC provider + CI role (never destroyed)
.github/workflows/  Terraform plan/apply and app build/deploy pipelines
Dockerfile          Multi-stage build, non-root runtime image
src/, test/         Application code (RealWorld backend)
```

## Deploying

**Prerequisites**
- An S3 bucket for Terraform state, configured in `backend.tf`.
- An AWS CLI profile that can create IAM resources, for the one-time bootstrap only.
- In GitHub, a repository variable `AWS_ROLE_ARN`, a secret `DB_PASSWORD`, and an environment named `production` with required reviewers.

**1. One-time bootstrap (OIDC role)**
```bash
cd bootstrap
terraform init && terraform apply
# Copy the role ARN from the output into the AWS_ROLE_ARN repository variable
```

**2. Infrastructure.** Open a PR that touches `terraform/`, review the plan, and merge. Then approve the `production` deployment in the Actions tab.

**3. App image.** On a fresh environment the ECR repository is empty. Run **Build and Deploy App** manually from the Actions tab. After that, every merge that changes app code deploys automatically.

**4. Database schema.** Connect to an instance with SSM Session Manager, then run:
```bash
cd ~
sudo dnf install -y postgresql16
curl -o dbinit.sql https://raw.githubusercontent.com/tls123qq/aws-infra-practice-project/master/src/db/migrations/dbinit.sql
psql "host=<rds-endpoint> dbname=realworld user=postgres sslmode=require" -f dbinit.sql
```

**5. Test**
```bash
curl http://<alb-dns>/health
curl -X POST http://<alb-dns>/api/users/ -H "Content-Type: application/json" \
  -d '{"user":{"username":"test","email":"test@test.com","password":"12345678"}}'
```

**Tear down.** The NAT Gateway, ALB, and RDS bill by the hour, so the environment is destroyed after each test cycle:
```bash
cd terraform && terraform destroy
```

## Debugging notes

Problems I ran into and how I diagnosed them:

| Symptom | Diagnosis | Fix |
| --- | --- | --- |
| ALB returned `502`, and the app restarted in a loop | `journalctl -u aws-infra-practice-app` on the instance showed `no pg_hba.conf entry ... no encryption`, because RDS PostgreSQL 16 enforces SSL | Added a `DB_SSL` option to the app and enabled TLS in the `pg` pool |
| CI failed with `Not authorized to perform sts:AssumeRoleWithWebIdentity` | Looked up the `AssumeRoleWithWebIdentity` events in **CloudTrail**. GitHub sent `sub` as `repo:owner@<id>/repo@<id>:...`, which did not match the trust policy pattern | Updated the trust policy to match the owner and repo IDs |
| Instance did not appear in Session Manager | The SSM agent had started before the instance role had SSM permissions | Attached `AmazonSSMManagedInstanceCore` and rebooted the instance |

## Known limitations and next steps

This project is deliberately scoped as an MVP. Things I would change for production:

- **Not fully highly available yet:** the ASG runs a single instance, there is one NAT Gateway, and RDS is single-AZ. The next steps are Multi-AZ RDS, one NAT per AZ, and a higher ASG minimum.
- **HTTP only.** Adding HTTPS needs a domain and an ACM certificate on the ALB.
- **Secrets:** the DB password and JWT secret end up in EC2 user data and Terraform state. These should move to Secrets Manager or SSM Parameter Store and be read at runtime.
- **TLS to RDS** does not verify the certificate (`rejectUnauthorized: false`). The fix is to bundle the RDS CA certificate.
- **Schema migration** (`dbinit.sql`) is run by hand. It should run as a migration step in the pipeline.
- **CI role permissions** are too broad (`AdministratorAccess`). They should be scoped down to least privilege.
- **Bootstrap gap:** after recreating the infrastructure, the build workflow has to be started by hand because ECR is empty.
- **AMI drift:** the AMI comes from the "latest AL2023" SSM parameter, so the launch template changes whenever Amazon publishes a new AMI.
- **Observability:** CloudWatch logs, metrics, and alarms are not set up yet.

## Credits

The application code is a TypeScript/Express implementation of the [RealWorld](https://github.com/gothinkster/realworld) API spec by [Merlin Webster (@mjftw)](https://github.com/mjftw), licensed under GPL-3.0. The original app README is kept at [`docs/APP_README.md`](docs/APP_README.md).
