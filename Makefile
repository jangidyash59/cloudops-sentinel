SHELL := /bin/bash
VENV  := .venv
PY    := $(VENV)/bin/python
TF    := terraform -chdir=terraform

.PHONY: help venv test lint run-local demo-local demo-docker demo-backup grafana-local tf-init tf-test tf-plan tf-apply tf-destroy deploy fmt clean

help:          ## Show targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-12s %s\n", $$1, $$2}'

$(VENV)/bin/activate: app/requirements-dev.txt
	python3 -m venv $(VENV) && $(PY) -m pip install -q -r app/requirements-dev.txt
	touch $@

venv: $(VENV)/bin/activate  ## Create local virtualenv

test: venv     ## Run unit tests
	cd app && ../$(PY) -m pytest -q

lint:          ## Shell syntax + shellcheck (if installed) + JSON validation
	@for f in scripts/*.sh; do bash -n $$f || exit 1; done
	@command -v shellcheck >/dev/null && shellcheck -S warning scripts/*.sh || echo "shellcheck not installed - skipped"
	@python3 -m json.tool monitoring/cloudwatch-agent.json >/dev/null
	@python3 -m json.tool monitoring/cloudwatch-agent.free.json >/dev/null
	@python3 -m json.tool monitoring/grafana/dashboards/cloudops-sentinel.json >/dev/null
	@python3 -m py_compile scripts/incident.py app/main.py
	@echo "lint ok"

run-local: venv  ## Run the app on :8000 with chaos enabled
	mkdir -p .local/data .local/logs
	cd app && DATA_DIR=../.local/data INCIDENT_LOG=../.local/logs/incidents.jsonl ENABLE_CHAOS=true \
		../$(VENV)/bin/uvicorn main:app --port 8000 --reload

demo-local: venv  ## End-to-end self-healing demo without Docker/AWS
	./scripts/demo_local.sh

demo-docker:   ## Failure-injection demo on Docker: crash, hang, stop, latency, restart budget, MTTR
	./scripts/demo_docker.sh

demo-backup:   ## Backup -> tamper check -> restore demo on Docker (SHA-256 verified)
	./scripts/demo_backup.sh

grafana-local: ## Grafana with the 19-panel dashboard on :3000 (no AWS data locally)
	docker compose -f docker-compose.local.yml --profile grafana up -d grafana
	@echo "Grafana: http://localhost:3000/d/cloudops-sentinel  (stop: docker compose -f docker-compose.local.yml --profile grafana down)"

fmt:           ## terraform fmt
	$(TF) fmt -recursive

tf-init:       ## terraform init
	$(TF) init

tf-test:       ## terraform test with a mocked AWS provider (free, no credentials)
	$(TF) test

tf-plan:       ## terraform plan
	$(TF) plan -out tfplan

tf-apply:      ## terraform apply (saved plan)
	$(TF) apply tfplan

tf-destroy:    ## terraform destroy
	$(TF) destroy

deploy:        ## Upload release to S3 and redeploy via SSM
	./scripts/deploy.sh

clean:         ## Remove local artefacts
	rm -rf .local dist terraform/.build app/.pytest_cache app/__pycache__ app/tests/__pycache__
