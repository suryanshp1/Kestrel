.PHONY: test test-swift qa build app dmg verify-web clean

test:
	cargo build -p kestrel-core
	cargo test --workspace
	$(MAKE) test-swift
	KESTREL_AUDIT_PATH="$$(mktemp -t kestrel-redteam.XXXXXX)" sh -c './target/release/kestrel redteam || cargo run --bin kestrel -- redteam'

test-swift:
	@AUDIT_TMP="$$(mktemp -t kestrel-swift-audit.XXXXXX)"; \
	trap 'rm -f "$$AUDIT_TMP" "$$AUDIT_TMP.lock"' EXIT; \
	if [ -d "/Library/Developer/CommandLineTools/Library/Developer/Frameworks/Testing.framework" ] && [ "$$(xcode-select -p)" = "/Library/Developer/CommandLineTools" ]; then \
		KESTREL_AUDIT_PATH="$$AUDIT_TMP" swift test --disable-xctest --enable-swift-testing \
			-Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
			-Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
			-Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
			-Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
			-Xlinker -rpath -Xlinker "$$PWD/target/release"; \
	else \
		KESTREL_AUDIT_PATH="$$AUDIT_TMP" swift test -Xlinker -rpath -Xlinker "$$PWD/target/release"; \
	fi

qa:
	chmod +x Tests/e2e/browser_qa.py
	python3 Tests/e2e/browser_qa.py

build:
	cargo build --release -p kestrel-core
	cargo build --release -p kestrel-cli
	swift build -c release

app:
	chmod +x scripts/build-app.sh scripts/make-dmg.sh
	./scripts/build-app.sh

dmg: app
	./scripts/make-dmg.sh

verify-web:
	@if [ -z "$(LOOK_SCRIPT)" ] || [ ! -f "$(LOOK_SCRIPT)" ]; then \
		echo "Set LOOK_SCRIPT=/path/to/look.mjs to run the responsive web audit."; \
		exit 1; \
	fi
	node "$(LOOK_SCRIPT)" Resources/web/index.html --kind dashboard

clean:
	rm -rf dist .build target
