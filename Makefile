.PHONY: check test build engine

# Everything CI checks. Run it before pushing: make -j3 check
check: test build engine

test:
	cd app && swift test --scratch-path .build/tests

build:
	cd app && swift build -c release

engine:
	cd engine && uv lock --check && python3 -m py_compile server.py
