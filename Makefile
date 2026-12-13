# Copyright (c) 2026 Benoit Chesneau.
# SPDX-License-Identifier: Apache-2.0

.PHONY: all compile doc check typography lint xref dialyzer ct test clean

all: compile

compile:
	rebar3 compile

doc:
	rebar3 ex_doc

# What every change has to pass locally. CI runs these too, plus ASan/UBSan on
# Linux (`.github/workflows/ci.yml') and locked dependency audits (`audit.yml').
check: typography lint xref dialyzer ct

typography:
	./scripts/check-typography.sh

lint:
	rebar3 lint

xref:
	rebar3 xref

dialyzer:
	rebar3 dialyzer

test: ct

ct:
	rebar3 ct

clean:
	rebar3 clean
	rm -rf _build/test/logs
