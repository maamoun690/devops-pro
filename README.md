# devops-pro

[![CI-CD](https://github.com/maamoun690/devops-pro/actions/workflows/ci-cd.yml/badge.svg)](https://github.com/maamoun690/devops-pro/actions/workflows/ci-cd.yml)

A small Flask API used to demonstrate an end-to-end DevOps workflow: automated testing, containerization, CI/CD, monitoring and Kubernetes deployment.

## Architecture

```mermaid
flowchart LR
  Dev[Developer] -->|git push| GH[GitHub]
  GH --> CI[GitHub Actions: tests and audit]
  CI -->|main branch| REG[(GHCR image)]
  subgraph Compose[Docker Compose]
    API[Flask API :8000]
    PROM[Prometheus :9090] -->|scrapes /metrics| API
    GRAF[Grafana :3000] --> PROM
  end
  subgraph K8s[Kubernetes with kind]
    SVC[Service] --> PODS[3 API pods]
  end
```

## Tech stack

| Area | Tool |
|---|---|
| Application | Python 3.12, Flask, Gunicorn |
| Testing | pytest, pip-audit |
| Containers | Docker, Docker Compose |
| CI/CD | GitHub Actions, GitHub Container Registry |
| Monitoring | Prometheus, Grafana |
| Orchestration | Kubernetes (kind) |

## Project structure

```text
devops-pro/
├── .github/workflows/ci-cd.yml   # pipeline
├── k8s/app.yaml                  # Deployment and Service
├── monitoring/                   # Prometheus and Grafana config
├── tests/test_app.py             # unit tests
├── app.py                        # API
├── Dockerfile
├── docker-compose.yml
└── requirements.txt
```

## API endpoints

| Method | Path | Description |
|---|---|---|
| GET | `/` | Welcome message and version |
| GET | `/health` | Health check |
| GET | `/metrics` | Prometheus metrics |

## Getting started

### Prerequisites

Git and Docker with Docker Compose. GitHub Codespaces also works if Docker cannot run locally.

### Run the full stack

```bash
git clone https://github.com/maamoun690/devops-pro.git
cd devops-pro
docker compose up -d --build
curl http://localhost:8000/health
```

| Service | URL |
|---|---|
| API | http://localhost:8000 |
| Prometheus | http://localhost:9090 |
| Grafana | http://localhost:3000 |

Grafana's default login is `admin` / `admin`. These defaults are for local demos only.

Stop the stack with `docker compose down`.

### Run the tests

```bash
python -m venv .venv
source .venv/bin/activate        # Windows: .\.venv\Scripts\Activate.ps1
pip install -r requirements.txt pytest
python -m pytest -v
```

## Monitoring

The API counts requests to `/` in `app_requests_total`. Prometheus scrapes it every 5 seconds. Query it in Prometheus or in Grafana's **Explore** view:

```promql
rate(app_requests_total[1m])
```

## CI/CD pipeline

| Job | Runs on | Steps |
|---|---|---|
| `test` | pull requests and pushes to `main` | Install dependencies, run tests, audit dependencies |
| `publish` | pushes to `main`, after `test` succeeds | Build the image and push it to GHCR |

Images are tagged `latest` and with the commit SHA. Deployment to Kubernetes is manual.

## Kubernetes deployment

Requires [kind](https://kind.sigs.k8s.io/) and `kubectl`.

```bash
kind create cluster --name devops
docker build -t devops-api:1.0 .
kind load docker-image devops-api:1.0 --name devops
kubectl apply -f k8s/app.yaml
kubectl rollout status deployment/devops-api
kubectl port-forward service/devops-api 8080:80
```

Open http://localhost:8080. The deployment runs 3 replicas with readiness and liveness probes, resource limits and a non-root user.

Clean up with `kind delete cluster --name devops`.

## Troubleshooting

| Problem | Solution |
|---|---|
| Cannot connect to the Docker API | Start Docker and wait until the engine is running |
| A port is already in use | Stop the other program or change the port in `docker-compose.yml` |
| Pods are not ready | Run `kubectl describe pod -l app=devops-api` |

## Roadmap

- Infrastructure as Code with Terraform
- GitOps deployment with Argo CD
- Alerting and Grafana dashboards

## Author

[maamoun690](https://github.com/maamoun690)

Live demo: https://goutte.onrender.com
