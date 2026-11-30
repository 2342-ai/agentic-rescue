# rescue-config against a sample slot in a fake root: proves that keys land in
# the environment, all three agent configurations, iwd, ssh and kmscon.
{
  runCommand,
  rescue-cli,
  jq,
  python3,
}:
runCommand "check-rescue-config"
  {
    nativeBuildInputs = [
      rescue-cli
      jq
      python3
    ];
  }
  ''
    set -x
    root=$TMPDIR/root
    mkdir -p $root/iso $root/persist $root/etc/agentic-rescue
    printf 'font-name=JetBrains Mono\nxkb-layout=us\n' > $root/etc/agentic-rescue/kmscon.conf.base
    cat > $root/etc/agentic-rescue/inference.json <<JSON
    {"enabled": true, "model": "test.gguf", "alias": "local", "baseURL": "http://127.0.0.1:8080/v1", "contextSize": 4096}
    JSON

    # ISO slot with padding, as the patch tool writes it.
    python3 - $root/iso/rescue-config.json <<'PY'
    import json, sys
    cfg = {"v": 1, "slot": "agentic-rescue-config-v1",
           "providers": {"2342ai": {"key": "k2342"}, "groq": {"key": "gsk_test"}},
           "wifi": [{"ssid": "Home Net", "psk": "secret"}, {"ssid": "Café", "psk": "x"}],
           "ssh_authorized_keys": ["ssh-ed25519 AAAATEST me"],
           "keymap": "de-latin1", "name": "Test Stick"}
    data = json.dumps(cfg, separators=(",", ":")).encode()
    open(sys.argv[1], "wb").write(data + b" " * (16384 - len(data)))
    PY
    # persist overrides the model
    echo '{"v":1,"model":"groq/openai/gpt-oss-120b"}' > $root/persist/rescue-config.json

    rescue-config --root $root apply > $TMPDIR/state.json
    cat $TMPDIR/state.json

    # environment
    grep -q "^AI2342_API_KEY=k2342$" $root/run/agentic-rescue/env
    grep -q "^GROQ_API_KEY=gsk_test$" $root/run/agentic-rescue/env
    test "$(stat -c %a $root/run/agentic-rescue/env)" = 600

    # opencode: v2 config format, custom 2342.ai provider, local provider, model from persist, permissions array, cli.json
    oc=$root/root/.config/opencode/opencode.json
    test "$(jq -r .update $oc)" = disable
    test "$(jq -r .model $oc)" = "groq/openai/gpt-oss-120b"
    test "$(jq -r '.providers."2342ai".settings.baseURL' $oc)" = "https://2342.ai/v1"
    test "$(jq -r '.providers."2342ai".env[0]' $oc)" = "AI2342_API_KEY"
    test "$(jq -r '.providers.local.settings.baseURL' $oc)" = "http://127.0.0.1:8080/v1"
    test "$(jq -r '.permissions[0] | "\(.action):\(.resource):\(.effect)"' $oc)" = "shell:*:allow"
    jq -e '.permissions | any(.action == "shell" and .resource == "mkfs*" and .effect == "ask")' $oc > /dev/null
    jq -e '.permissions | any(.action == "edit" and .resource == "*" and .effect == "ask")' $oc > /dev/null
    test "$(jq -r '.instructions[0]' $oc)" = /etc/agentic-rescue/AGENTS.md
    test "$(jq -r .theme.name $root/root/.config/opencode/cli.json)" = tokyonight

    # Claude Code goes through 2342.ai because no Anthropic key is set
    cl=$root/root/.claude/settings.json
    test "$(jq -r .env.ANTHROPIC_BASE_URL $cl)" = "https://2342.ai"
    test "$(jq -r .env.ANTHROPIC_AUTH_TOKEN $cl)" = k2342
    test "$(jq -r .attribution.commit $cl)" = ""
    test "$(jq -r .attribution.pr $cl)" = ""
    test "$(jq -r '.includeCoAuthoredBy // "absent"' $cl)" = absent
    jq -e '.permissions.allow | index("Bash(lsblk *)") != null' $cl > /dev/null
    jq -e '.permissions.ask | index("Bash(mkfs*)") != null' $cl > /dev/null
    test -L $root/root/.claude/CLAUDE.md
    test "$(jq -r '.projects."/root".hasTrustDialogAccepted' $root/root/.claude.json)" = true
    test "$(jq -r '.projects."/mnt".hasTrustDialogAccepted' $root/root/.claude.json)" = true

    # Codex goes through 2342.ai with the responses wire API and execpolicy rules
    cx=$root/root/.codex/config.toml
    grep -q '^model_provider = "2342ai"$' $cx
    grep -q '^base_url = "https://2342.ai/v1"$' $cx
    grep -q '^wire_api = "responses"$' $cx
    grep -q '^env_key = "AI2342_API_KEY"$' $cx
    grep -q '^\[projects."/root"\]$' $cx
    # top-level keys must come before the first table
    test "$(grep -n '^model_provider' $cx | cut -d: -f1)" -lt "$(grep -n '^\[' $cx | head -1 | cut -d: -f1)"
    cx_rules=$root/root/.codex/rules/default.rules
    test -f $cx_rules
    grep -q '^prefix_rule(' $cx_rules
    grep -q '"mkfs.ext4"' $cx_rules
    grep -q '"luksFormat"' $cx_rules

    # iwd: plain and hex-encoded SSID file names
    grep -q '^Passphrase=secret$' "$root/var/lib/iwd/Home Net.psk"
    test -f "$root/var/lib/iwd/=436166c3a9.psk"

    # ssh, keymap
    grep -q AAAATEST $root/root/.ssh/authorized_keys
    grep -q '^xkb-layout=de$' $root/run/agentic-rescue/kmscon/kmscon.conf
    ! grep -q '^xkb-layout=us$' $root/run/agentic-rescue/kmscon/kmscon.conf

    # runtime set/unset round trip, direct Anthropic approval, numeric key string preservation, and masking
    rescue-config --root $root set providers.anthropic.key sk-ant-api03-verylongtestkey-1234
    test "$(jq -r .env.ANTHROPIC_BASE_URL $cl)" = null
    test "$(jq -r .env.ANTHROPIC_API_KEY $cl)" = sk-ant-api03-verylongtestkey-1234
    jq -e '.customApiKeyResponses.approved | index("verylongtestkey-1234") != null' $root/root/.claude.json > /dev/null
    rescue-config --root $root show | grep -q 'sk-ant…1234'
    ! rescue-config --root $root show | grep -q verylongtestkey
    rescue-config --root $root unset providers.anthropic.key
    test "$(jq -r .env.ANTHROPIC_BASE_URL $cl)" = "https://2342.ai"

    rescue-config --root $root set providers.2342ai.key 123456
    jq -e '(.env.ANTHROPIC_AUTH_TOKEN | type) == "string" and .env.ANTHROPIC_AUTH_TOKEN == "123456"' $cl > /dev/null

    # empty root: nothing configured, still valid output
    empty=$TMPDIR/empty
    mkdir -p $empty/iso
    rescue-config --root $empty apply | jq -e '.providers == [] and .model == null' > /dev/null
    test -f $empty/root/.config/opencode/opencode.json

    touch $out
  ''
