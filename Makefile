# Developer entry points for this chart repository.
#
# Everything here runs locally without a cluster except `install`, which
# needs Docker and kind. CI runs the same targets, so a green `make verify`
# locally is a good predictor of a green pull request.

CT_CONFIG   := test/configs/ct-config.yaml
KIND_CONFIG := test/configs/kind-config.yaml
GO_SOURCE   := ./...
CHARTS      := $(sort $(patsubst charts/%/Chart.yaml,%,$(wildcard charts/*/Chart.yaml)))

.DEFAULT_GOAL := verify

## verify: everything a pull request is checked against, minus the kind install
# Uses lint-all rather than lint: the changed-chart comparison needs
# origin/main, which a fresh clone or a detached worktree may not have.
verify: tools lint-all docs-check test
.PHONY: verify

## tools: fail early with a readable message if a required binary is missing
tools:
	@missing=0; \
	for bin in helm ct helm-docs go; do \
	  command -v $$bin >/dev/null 2>&1 || { echo "missing: $$bin  (mise install)"; missing=1; }; \
	done; \
	for bin in yamale yamllint; do \
	  command -v $$bin >/dev/null 2>&1 || { echo "missing: $$bin  (pipx install $$bin) - ct lint needs it"; missing=1; }; \
	done; \
	[ $$missing -eq 0 ] || { echo; echo "Install the tools above and try again."; exit 1; }
	@helm version --short
.PHONY: tools

## lint: ct lint over charts changed against the target branch
lint:
	ct lint --config $(CT_CONFIG)
.PHONY: lint

## lint-all: ct lint over every chart, ignoring what changed
lint-all:
	ct lint --config $(CT_CONFIG) --all
.PHONY: lint-all

## lint-chart: ct lint one chart, e.g. make lint-chart CHART=charts/generic
lint-chart:
	@[ -n "$(CHART)" ] || { echo "Usage: make lint-chart CHART=charts/<name>"; exit 1; }
	ct lint --config $(CT_CONFIG) --charts $(CHART)
.PHONY: lint-chart

## template: render every chart with its default values
template:
	@for chart in $(CHARTS); do \
	  echo "--- $$chart"; \
	  helm template release-name charts/$$chart >/dev/null || exit 1; \
	done
	@echo "all charts render"
.PHONY: template

## test: go vet, gofmt check, then the render tests
test: vet fmt-check
	cd test && go test $(GO_SOURCE)
.PHONY: test

## test-verbose: the render tests with per-case output
test-verbose: vet fmt-check
	cd test && go test -v $(GO_SOURCE)
.PHONY: test-verbose

vet:
	cd test && go vet $(GO_SOURCE)
.PHONY: vet

## fmt: rewrite Go test sources with gofmt
fmt:
	cd test && gofmt -w .
.PHONY: fmt

fmt-check:
	@cd test && unformatted=$$(gofmt -l .); \
	if [ -n "$$unformatted" ]; then \
	  echo "gofmt needed:"; echo "$$unformatted"; echo "run: make fmt"; exit 1; \
	fi
.PHONY: fmt-check

## docs: regenerate every chart README from values.yaml annotations
docs:
	helm-docs --chart-search-root charts
.PHONY: docs

## docs-check: fail if a README is stale against values.yaml
docs-check:
	@helm-docs --chart-search-root charts --dry-run >/dev/null 2>&1 || { \
	  echo "helm-docs failed to render"; exit 1; }
	@tmp=$$(mktemp -d); cp -R charts "$$tmp/charts"; \
	helm-docs --chart-search-root "$$tmp/charts" >/dev/null 2>&1; \
	if ! diff -ru charts "$$tmp/charts" >/dev/null 2>&1; then \
	  echo "README.md is out of date with values.yaml:"; \
	  diff -ru charts "$$tmp/charts" || true; \
	  rm -rf "$$tmp"; echo; echo "run: make docs"; exit 1; \
	fi; \
	rm -rf "$$tmp"; echo "READMEs are current"
.PHONY: docs-check

## package: build chart archives into dist/
package:
	@mkdir -p dist
	@for chart in $(CHARTS); do helm package charts/$$chart -d dist || exit 1; done
	helm repo index dist
	@echo "packages in dist/"
.PHONY: package

## install: create a kind cluster and run ct install against it
install:
	@command -v kind >/dev/null || { echo "kind is not installed"; exit 1; }
	kind create cluster --config $(KIND_CONFIG) || true
	ct install --config $(CT_CONFIG) --all
.PHONY: install

## install-clean: delete the kind cluster created by `make install`
install-clean:
	kind delete cluster --name helm-testing
.PHONY: install-clean

## create-chart: scaffold a new chart, e.g. make create-chart NAME=foo
create-chart:
	@[ -n "$(NAME)" ] || { echo "Usage: make create-chart NAME=<name>"; exit 1; }
	@[ ! -d "charts/$(NAME)" ] || { echo "charts/$(NAME) already exists"; exit 1; }
	helm create charts/$(NAME)
	@mkdir -p charts/$(NAME)/ci
	@echo "Created charts/$(NAME). Next:"
	@echo "  1. Edit charts/$(NAME)/Chart.yaml (description, kubeVersion, sources)"
	@echo "  2. Annotate values.yaml with '# --' comments for helm-docs"
	@echo "  3. Add charts/$(NAME)/ci/<case>-values.yaml fixtures"
	@echo "  4. make lint-chart CHART=charts/$(NAME) && make docs && make test"
.PHONY: create-chart

## clean: remove build output
clean:
	rm -rf dist
.PHONY: clean

## help: list these targets
help:
	@grep -E '^## ' $(MAKEFILE_LIST) | sed 's/^## /  /'
.PHONY: help
