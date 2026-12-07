THIS_FILE := $(lastword $(MAKEFILE_LIST))

.PHONY: help
help: ## Display this help.
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(THIS_FILE)

##@ Development

.PHONY: tools
tools: ## Install shellcheck and shfmt into tmp/bin.
	./hack/tools.sh

.PHONY: shellcheck
shellcheck: ## Run shellcheck on the bash scripts.
	./hack/lint.sh shellcheck

.PHONY: shfmt
shfmt: ## Check bash formatting. Does not rewrite files.
	./hack/lint.sh shfmt

.PHONY: fmt
fmt: ## Rewrite bash scripts with shfmt.
	./hack/lint.sh fmt

.PHONY: lint
lint: shellcheck shfmt ## Run shellcheck and shfmt.
