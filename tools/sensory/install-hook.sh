#!/bin/sh
# Install the post-commit hook that keeps graph.db fresh (CONTRACT.md).
# Regen runs in the background so commits stay fast; the MCP server's stale
# flag covers the window until it lands.
set -e
ROOT="$(git rev-parse --show-toplevel)"
HOOK="$ROOT/.git/hooks/post-commit"
cat > "$HOOK" <<'EOF'
#!/bin/sh
# sensory: regenerate the code graph off the new HEAD (background, logged)
ROOT="$(git rev-parse --show-toplevel)"
if [ -d "$ROOT/tools/sensory/node_modules" ]; then
  (cd "$ROOT/tools/sensory" && npm run --silent regen > .regen.log 2>&1 &)
fi
EOF
chmod +x "$HOOK"
echo "installed: $HOOK"
