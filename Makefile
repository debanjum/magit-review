EMACS ?= emacs
# Where to find magit and its dependencies: a straight.el build tree if
# there is one, else the packages installed with package.el.  Override
# e.g. with MAGIT_LOAD_PATH="-L ...".
STRAIGHT_BUILD ?= $(HOME)/.emacs.d/straight/build
MAGIT_DEPS = magit magit-section transient with-editor compat llama cond-let dash
MAGIT_LOAD_PATH ?= $(or $(strip $(foreach d,$(MAGIT_DEPS),$(if $(wildcard $(STRAIGHT_BUILD)/$(d)),-L $(STRAIGHT_BUILD)/$(d)))),--eval "(package-activate-all)")

# Dependencies come first so that this checkout shadows any installed copy.
BATCH = $(EMACS) -Q --batch $(MAGIT_LOAD_PATH) -L . -L test

ELS = $(wildcard magit-review*.el)

.PHONY: all compile test test-core test-ui test-web lint checkdoc package-lint clean

all: compile test

compile:
	$(BATCH) --eval "(setq byte-compile-error-on-warn t)" -f batch-byte-compile $(ELS)

TESTS = $(wildcard test/*-test.el)

test-core:
	$(BATCH) -l test/magit-review-core-test.el -f ert-run-tests-batch-and-exit

test-ui:
	$(BATCH) -l test/magit-review-ui-test.el -f ert-run-tests-batch-and-exit

test:
	$(BATCH) $(foreach t,$(TESTS),-l $(t)) -f ert-run-tests-batch-and-exit

test-web:
	bun test web/test

# package-lint must be on the load path: install it with package.el, or
# pass e.g. LINT_LOAD_PATH="-L /path/to/package-lint".
LINT_LOAD_PATH ?=

lint: checkdoc package-lint

# checkdoc only prints its findings, so count them and fail on any.
checkdoc:
	$(BATCH) -l checkdoc --eval "(let ((n 0)) (advice-add 'checkdoc-error :before (lambda (&rest _) (setq n (1+ n)))) (dolist (f '($(foreach f,$(ELS),\"$(f)\"))) (checkdoc-file f)) (kill-emacs (min n 1)))"

package-lint:
	$(BATCH) $(LINT_LOAD_PATH) -l package-lint --eval "(setq package-lint-main-file \"magit-review.el\")" -f package-lint-batch-and-exit $(ELS)

clean:
	rm -f *.elc test/*.elc
