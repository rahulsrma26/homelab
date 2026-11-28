#!/usr/bin/env bats
# Integration tests for the rest of labber's commands (the ones integration.bats doesn't
# cover): restart, logs, shell, go, reinstall, deploy, self-install/self-update,
# completion, tool, the menu, uninstall-keeping-the-folder and clean.
# Run ON the test VM by run-vm.sh, after integration.bats. Same environment variables.
#
# Note: this replaces the VM's installed labber (/usr/local/lib/labber, linked from
# /usr/local/bin/labber) with the labber under test, and `clean` prunes ALL unused
# Docker data on the VM — throwaway VMs only.

SVC=labber-test

setup_file() {
    export SVC_DIR="$LABBER_SERVICE_BASE/$SVC"
    if [ -d "$SVC_DIR" ]; then (cd "$SVC_DIR" && docker compose down --remove-orphans >/dev/null 2>&1) || true; fi
    sudo -n rm -rf "$LABBER_SERVICE_BASE"
    mkdir -p "$LABBER_SERVICE_BASE"
    # fresh install to work with (answers: generate secrets · api_token · web_host · web_port · Enter when ready)
    script -qefc "bash $LABBER $SVC install" /dev/null <<< $'\nfixture-token\n\n\n\n' >/dev/null
}

teardown_file() {
    if [ -d "$SVC_DIR" ]; then (cd "$SVC_DIR" && docker compose down --remove-orphans >/dev/null 2>&1) || true; fi
    docker image rm labber-test-job >/dev/null 2>&1 || true
    sudo -n rm -rf "$LABBER_SERVICE_BASE"
    # leave the VM with the labber under test installed (not the bumped test copy)
    install_tested
}

# install the labber under test the way labber installs itself
install_tested() {
    sudo -n bash -c 'source "$1"; labber_place "$(dirname "$1")"' _ "$LABBER" < /dev/null
}

# a tarball like GitHub's of the labber under test, with version $2 → $1
make_bundle() {
    local b="$BATS_FILE_TMPDIR/bundle"; rm -rf "$b"; mkdir -p "$b/homelab-main"
    cp -R "$(dirname "$LABBER")" "$b/homelab-main/labber"
    sed -i "s/^VERSION=.*/VERSION=\"$2\"/" "$b/homelab-main/labber/labber"
    tar -czf "$1" -C "$b" homelab-main
}

tty_run() {
    local input="$1"; shift
    local cmd; printf -v cmd '%q ' "$@"
    run script -qefc "$cmd" /dev/null <<< "$input"
    output=$(printf '%s' "$output" | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r')
}

lbr() { run bash "$LABBER" "$@" < /dev/null; }
web_id() { docker inspect -f '{{.Id}}' "$SVC-web-1" 2>/dev/null; }
web_running() { [ "$(docker inspect -f '{{.State.Running}}' "$SVC-web-1" 2>/dev/null)" = true ]; }

# ── per-service commands ──────────────────────────────────────────────────────

@test "source selection: dirty checkout deploys without pushing; missing ref preserves containers" {
    local checkout="$BATS_TEST_TMPDIR/checkout" before env_before
    git clone -q "${LABBER_REPO#file://}" "$checkout"
    # No commit: changes must come from the selected working tree.
    sed -i '/- PASSWORD=/a\      - SOURCE_MARKER=local-checkout' "$checkout/services/$SVC/docker-compose.yml"
    echo local-file > "$checkout/services/$SVC/untracked.txt"
    echo must-not-deploy > "$checkout/services/$SVC/.env"
    env_before=$(cat "$SVC_DIR/.env")
    lbr --source "$checkout" "$SVC" update
    echo "$output"
    [ "$status" -eq 0 ]
    web_running
    [ "$(docker exec "$SVC-web-1" printenv SOURCE_MARKER)" = local-checkout ]
    [ "$(cat "$SVC_DIR/untracked.txt")" = local-file ]
    [ "$(cat "$SVC_DIR/.env")" = "$env_before" ]
    before=$(web_id)
    run env CLONE_RETRY_DELAY=0 bash "$LABBER" --source "file://$checkout" --ref missing "$SVC" update </dev/null
    [ "$status" -ne 0 ]
    [ "$(web_id)" = "$before" ]
    web_running
    # Switch back to the default committed source and exercise deletion tracking.
    lbr "$SVC" update
    [ "$status" -eq 0 ]
    [ ! -e "$SVC_DIR/untracked.txt" ]
    [ -z "$(docker exec "$SVC-web-1" printenv SOURCE_MARKER || true)" ]
}

@test "status lists the service's containers" {
    lbr "$SVC" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"$SVC-web-1"* ]]
}

@test "restart recreates the containers" {
    before=$(web_id)
    lbr "$SVC" restart
    [ "$status" -eq 0 ]
    after=$(web_id)
    [ -n "$after" ]
    [ "$after" != "$before" ]
}

@test "health rejects a stopped application after its one-shot dependency completed" {
    (cd "$SVC_DIR" && docker compose stop web) >/dev/null
    code=$(docker inspect -f '{{.State.ExitCode}}' "$SVC-web-1")
    run bash -c 'source "$1"; HEALTH_SETTLE=0 HEALTH_TIMEOUT=0; wait_healthy "$2"' _ "$LABBER" "$SVC_DIR"
    # Bring the fixture back before assertions so a failure cannot affect later tests.
    (cd "$SVC_DIR" && docker compose up -d web) >/dev/null
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$SVC-web-1"*"code $code"* ]]
}

@test "health rejects a standalone command that exits zero without a completion dependency" {
    d="$BATS_TEST_TMPDIR/standalone"; mkdir -p "$d"
    project="labber-health-$BASHPID"
    printf 'name: %s\nservices:\n  web:\n    image: busybox:1.37\n    command: ["true"]\n    restart: "no"\n    network_mode: none\n' "$project" > "$d/docker-compose.yml"
    (cd "$d" && docker compose up -d) >/dev/null
    # Wait for the deliberately short command to finish before checking its state.
    id=$(cd "$d" && docker compose ps -aq web)
    docker wait "$id" >/dev/null
    run bash -c 'source "$1"; HEALTH_SETTLE=0 HEALTH_TIMEOUT=0; wait_healthy "$2"' _ "$LABBER" "$d"
    (cd "$d" && docker compose down --remove-orphans) >/dev/null
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *'stopped with exit code 0'* ]]
}

@test "rebuild: failed build preserves running containers and releases rollback tags" {
    before=$(web_id)
    cp "$SVC_DIR/job/Dockerfile" "$BATS_TEST_TMPDIR/Dockerfile"
    printf 'THIS_IS_NOT_A_DOCKERFILE\n' > "$SVC_DIR/job/Dockerfile"
    lbr "$SVC" rebuild
    cp "$BATS_TEST_TMPDIR/Dockerfile" "$SVC_DIR/job/Dockerfile"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *'existing containers were not stopped'* ]]
    [ "$(web_id)" = "$before" ]
    web_running
    [ -z "$(docker images -q labber-rollback)" ]
}

@test "rebuild: failed pull preserves running containers" {
    before=$(web_id)
    cp "$SVC_DIR/docker-compose.yml" "$BATS_TEST_TMPDIR/compose.yml"
    sed -i 's|busybox:1.37|busybox:labber-test-tag-does-not-exist|' "$SVC_DIR/docker-compose.yml"
    lbr "$SVC" rebuild
    cp "$BATS_TEST_TMPDIR/compose.yml" "$SVC_DIR/docker-compose.yml"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *'existing containers were not stopped'* ]]
    [ "$(web_id)" = "$before" ]
    web_running
}

@test "rebuild: a new image that fails is rolled back to the one before" {
    job_id() { docker image inspect -f '{{.Id}}' labber-test-job; }
    before=$(job_id)
    cp "$SVC_DIR/job/Dockerfile" "$BATS_FILE_TMPDIR/Dockerfile.good"
    printf 'FROM busybox:1.37\nCMD ["false"]\n' > "$SVC_DIR/job/Dockerfile"
    # answer: roll back? (Enter = yes)
    tty_run $'\n' bash "$LABBER" "$SVC" rebuild
    echo "$output"
    [[ "$output" == *"didn't come up healthy"* ]]
    [[ "$output" == *'job exited with code 1'* || "$output" == *'service "job"'*'exit 1'* ]]
    [[ "$output" == *"rolled back"* ]]
    [ "$(job_id)" = "$before" ]
    [ "$(docker inspect -f '{{.State.ExitCode}}' "$SVC-job-1")" = 0 ]
    web_running
    cp "$BATS_FILE_TMPDIR/Dockerfile.good" "$SVC_DIR/job/Dockerfile"
}

@test "rebuild without a terminal: reports the failure, exits 1, changes nothing back" {
    printf 'FROM busybox:1.37\nCMD ["false"]\n' > "$SVC_DIR/job/Dockerfile"
    lbr "$SVC" rebuild
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"left as it is (no terminal)"* ]]
    cp "$BATS_FILE_TMPDIR/Dockerfile.good" "$SVC_DIR/job/Dockerfile"
    lbr "$SVC" rebuild
    [ "$status" -eq 0 ]
}

@test "update: a repo change that breaks the service is rolled back, files included" {
    repo="${LABBER_REPO#file://}"
    compose_before=$(cat "$SVC_DIR/docker-compose.yml")
    sed -i 's|command: \["httpd".*|command: ["sh", "-c", "exit 3"]|' "$repo/services/$SVC/docker-compose.yml"
    echo 'BROKEN_SETTING=1' >> "$repo/services/$SVC/.env.example"
    git -C "$repo" -c user.name=labber-test -c user.email=labber-test@localhost commit -qam "fixture: break web"
    tty_run $'\n' bash "$LABBER" "$SVC" update
    echo "$output"
    git -C "$repo" reset -q --hard HEAD~1
    [[ "$output" == *"web"*"keeps restarting"* ]]
    [[ "$output" == *"restored the service's previous files"* ]]
    [[ "$output" == *"rolled back"* ]]
    [ "$(cat "$SVC_DIR/docker-compose.yml")" = "$compose_before" ]
    ! grep -q BROKEN_SETTING "$SVC_DIR/.env.example" || false
    web_running    # the images kept for the rollback are released again
    [ -z "$(docker images -q labber-rollback)" ]
}

@test "update --rollback-on-failure: a digest-pinned image that breaks comes back by itself, its state too" {
    repo="${LABBER_REPO#file://}"
    export LABBER_STATE_BAK="$BATS_TEST_TMPDIR/state-bak"
    dig=$(docker image inspect -f '{{index .RepoDigests 0}}' busybox:1.37); dig=${dig#*@}
    # pinned by digest like every template, with its data folder as labber.yml state
    sed -i "s|image: busybox:1.37$|image: busybox:1.37@$dig|" "$repo/services/$SVC/docker-compose.yml"
    printf 'state: [./data]\n' > "$repo/services/$SVC/labber.yml"
    git -C "$repo" add -A; git -C "$repo" -c user.name=labber-test -c user.email=labber-test@localhost commit -qm "fixture: pin by digest"
    lbr "$SVC" update
    [ "$status" -eq 0 ]
    echo before | sudo -n tee "$SVC_DIR/data/www/marker" >/dev/null     # the container's folder: root's
    # the broken version writes to its state before it fails
    sed -i 's|command: \["httpd".*|command: ["sh", "-c", "echo broken > /www/marker; exit 3"]|' "$repo/services/$SVC/docker-compose.yml"
    git -C "$repo" -c user.name=labber-test -c user.email=labber-test@localhost commit -qam "fixture: break web"
    lbr "$SVC" update --rollback-on-failure
    git -C "$repo" reset -q --hard HEAD~2
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"rolling back by itself"* ]]
    [[ "$output" == *"rolled back — running the previous version"* ]]
    [ "$(sudo -n cat "$SVC_DIR/data/www/marker")" = before ]     # what the failed version wrote is gone
    grep -q "busybox:1.37@$dig" "$SVC_DIR/docker-compose.yml"
    web_running
    [ -z "$(sudo -n ls -A "$LABBER_STATE_BAK")" ]        # no copy left behind
    lbr "$SVC" update                                     # back to the plain fixture
    [ "$status" -eq 0 ]
    sudo -n rm -f "$SVC_DIR/data/www/marker"
}

@test "update: a digest-pinned image the service ran before goes, unless a container still uses it" {
    repo="${LABBER_REPO#file://}"
    docker pull -q busybox:1.36 >/dev/null; docker pull -q busybox:1.35 >/dev/null
    d36=$(docker image inspect -f '{{index .RepoDigests 0}}' busybox:1.36); d36=${d36#*@}
    d35=$(docker image inspect -f '{{index .RepoDigests 0}}' busybox:1.35); d35=${d35#*@}
    id36=$(docker image inspect -f '{{.Id}}' busybox:1.36)
    id35=$(docker image inspect -f '{{.Id}}' busybox:1.35)
    pin() {
        sed -i "s|^    image: busybox:.*$|    image: busybox:$1|" "$repo/services/$SVC/docker-compose.yml"
        git -C "$repo" -c user.name=labber-test -c user.email=labber-test@localhost commit -qam "fixture: busybox $1"
    }
    pin "1.36@$d36"; lbr "$SVC" update; [ "$status" -eq 0 ]
    # another container still uses 1.36: it stays when the service moves on
    docker create --name labber-test-keeper busybox:1.36 >/dev/null
    pin "1.35@$d35"; lbr "$SVC" update; echo "$output"; [ "$status" -eq 0 ]
    docker image inspect "$id36" >/dev/null
    docker rm labber-test-keeper >/dev/null
    # nothing uses 1.35 once the service is back on 1.36: it goes, with its name
    pin "1.36@$d36"; lbr "$SVC" update; echo "$output"; [ "$status" -eq 0 ]
    git -C "$repo" reset -q --hard HEAD~3
    run docker image inspect "$id35"
    [ "$status" -ne 0 ]
    web_running
    [ "$(docker inspect -f '{{.Image}}' "$SVC-web-1")" = "$id36" ]
    lbr "$SVC" update                                     # back to the plain fixture
    [ "$status" -eq 0 ]
}

@test "logs follows the service's logs" {
    run timeout 5 bash "$LABBER" "$SVC" logs < /dev/null
    [ "$status" -eq 124 ]    # still following when the timeout stopped it
}

@test "logs <container>: only that container (by service or container name), options passed on" {
    # httpd logs nothing by itself: a line on web's own stdout, so its logs have something to show
    (cd "$SVC_DIR" && docker compose exec -T web sh -c 'echo labber-logs-test > /proc/1/fd/1')
    run timeout 5 bash "$LABBER" "$SVC" logs web --tail 1 < /dev/null
    echo "$output"
    [ "$status" -eq 124 ]
    [[ "$output" == *"web-1"*labber-logs-test* ]]
    [[ "$output" != *"job-1"* ]]
    ctr=$(cd "$SVC_DIR" && docker compose ps -a --format '{{.Name}}' web)
    run timeout 5 bash "$LABBER" "$SVC" logs "$ctr" --tail=1 < /dev/null
    [ "$status" -eq 124 ]
    [[ "$output" != *"job-1"* ]]
    run timeout 5 bash "$LABBER" "$SVC" logs nosuch < /dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"no container 'nosuch' in $SVC — it has:"*web* ]]
    run timeout 5 bash "$LABBER" "$SVC" logs web job < /dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *usage* ]]
    run timeout 5 bash "$LABBER" "$SVC" logs --tail < /dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"--tail needs a value"* ]]
}

@test "shell opens sh when the container has no bash" {
    tty_run $'echo inside-$((6*7))\nexit\n' bash "$LABBER" "$SVC" shell
    echo "$output"
    [[ "$output" == *"inside-42"* ]]
}

@test "reinstall over an existing install keeps .env and stays up" {
    secret=$(grep '^SECRET=' "$SVC_DIR/.env")
    tty_run $'y\n' bash "$LABBER" "$SVC" install
    echo "$output"
    [[ "$output" == *"already installed"* ]]
    [ "$(grep '^SECRET=' "$SVC_DIR/.env")" = "$secret" ]
    [ "$(docker inspect -f '{{.State.Running}}' "$SVC-web-1")" = true ]
}

@test "deploy is an alias for install (answering no aborts)" {
    tty_run $'n\n' bash "$LABBER" "$SVC" deploy
    [[ "$output" == *"already installed"* ]]
    [[ "$output" == *"aborted"* ]]
}

@test "deploy without a service offers the repo's services to pick from" {
    repo="${LABBER_REPO#file://}"
    n=$(find "$repo/services" -maxdepth 3 -name docker-compose.yml -exec dirname {} \; \
        | sed "s|^$repo/services/||" | sort | grep -nx "$SVC" | cut -d: -f1)
    [ -n "$n" ]
    tty_run "$n"$'\nn\n' bash "$LABBER" deploy
    echo "$output"
    [[ "$output" == *"Select service to install"* ]]
    [[ "$output" == *"'$SVC' already installed"* ]]
}

@test "update for a service that isn't in the repo fails clearly" {
    mkdir -p "$LABBER_SERVICE_BASE/not-in-repo"
    printf 'services: {}\n' > "$LABBER_SERVICE_BASE/not-in-repo/docker-compose.yml"
    lbr not-in-repo update
    [ "$status" -eq 1 ]
    [[ "$output" == *"not found in repo"* ]]
    rm -rf "$LABBER_SERVICE_BASE/not-in-repo"
}

# ── labber itself ─────────────────────────────────────────────────────────────

@test "install: puts labber in /usr/local/lib/labber, linked from /usr/local/bin, with shell function and completion" {
    # answers: overwrite the existing labber? · enable tab completion?
    tty_run $'y\ny\n' bash "$LABBER" install
    echo "$output"
    [ "$(readlink /usr/local/bin/labber)" = /usr/local/lib/labber/labber ]
    cmp -s "$LABBER" /usr/local/bin/labber
    diff -r "$(dirname "$LABBER")/files" /usr/local/lib/labber/files
    [ "$(stat -c '%U %a' /usr/local/lib/labber/labber)" = "root 755" ]
    [ ! -e /usr/local/bin/labber.new ]
    [ ! -e /usr/local/lib/labber.new ]
    [ ! -e /usr/local/lib/labber.old ]
    [ "$(grep -cx '# labber shell function' ~/.bashrc)" -eq 1 ]
    [ "$(grep -cx '# labber completion' ~/.bashrc)" -eq 1 ]
}

@test "go: the shell function changes into the service folder" {
    run bash -ic "labber $SVC go && pwd" < /dev/null
    [ "${lines[-1]}" = "$SVC_DIR" ]
}

@test "completion offers global commands" {
    run bash -ic 'COMP_WORDS=(labber che); COMP_CWORD=1; _labber_complete; echo "${COMPREPLY[*]}"' < /dev/null
    [[ "${lines[-1]}" == *check-updates* ]]
    run bash -ic 'COMP_WORDS=(labber some-svc re); COMP_CWORD=2; _labber_complete; echo "${COMPREPLY[*]}"' < /dev/null
    [[ "${lines[-1]}" == *restart* && "${lines[-1]}" == *rebuild* ]]
}

@test "update: self-updates when script or assets change, skips identical content" {
    newer="$BATS_FILE_TMPDIR/labber-newer.tar.gz"
    make_bundle "$newer" 99.0.0
    run env LABBER_URL="file://$newer" bash /usr/local/bin/labber update < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"labber updated"*"v99.0.0"* ]]
    [[ "$output" == *"shell integration already current"* ]]       # same blocks: rc files untouched
    [[ "$output" != *"source ~/"* ]]
    grep -qx 'VERSION="99.0.0"' /usr/local/lib/labber/labber
    [ -f /usr/local/lib/labber/files/alloy/base.alloy ]
    run env LABBER_URL="file://$newer" bash /usr/local/bin/labber update < /dev/null
    [[ "$output" == *"already on latest (v99.0.0)"* ]]
    install_tested
}

@test "upgrade from a pre-4.0 labber: update installs the forwarder, which moves to the new layout" {
    old="$(dirname "$LABBER")/../old/labber"
    [ -f "$old" ] || skip "no pre-4.0 labber shipped"
    sudo -n rm -rf /usr/local/lib/labber
    sudo -n install -m 755 "$old" /usr/local/bin/labber
    # the old labber self-updates from services/labber (here: the forwarder under test)
    fwd="$(dirname "$LABBER")/../services/labber"
    run env LABBER_URL="file://$fwd" bash /usr/local/bin/labber update < /dev/null
    echo "$output"
    [[ "$output" == *"labber updated"* ]]
    cmp -s "$fwd" /usr/local/bin/labber
    # its next run moves it to /usr/local/lib/labber and runs the command
    bundle="$BATS_FILE_TMPDIR/labber-current.tar.gz"
    make_bundle "$bundle" "$(grep -m1 '^VERSION=' "$LABBER" | cut -d'"' -f2)"
    run env LABBER_URL="file://$bundle" /usr/local/bin/labber ls < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"labber moved to /usr/local/lib/labber"* ]]
    [[ "$output" == *"$SVC"* ]]
    [ "$(readlink /usr/local/bin/labber)" = /usr/local/lib/labber/labber ]
    [ -f /usr/local/lib/labber/files/health-check.sh ]
    # and from then on it's the new labber
    run env LABBER_URL="file://$bundle" /usr/local/bin/labber update < /dev/null
    [[ "$output" == *"already on latest"* ]]
    install_tested
}

@test "the forwarder still works for the old one-line setup/install commands" {
    fwd="$(dirname "$LABBER")/../services/labber"
    bundle="$BATS_FILE_TMPDIR/labber-current.tar.gz"
    [ -f "$bundle" ] || make_bundle "$bundle" "$(grep -m1 '^VERSION=' "$LABBER" | cut -d'"' -f2)"
    run env LABBER_URL="file://$bundle" bash -c "bash <(cat '$fwd') help" < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"labber v"* ]]
    # not the installed labber: nothing on the system changes
    [ "$(readlink /usr/local/bin/labber)" = /usr/local/lib/labber/labber ]
}

@test "tool ls lists the repo's tools" {
    lbr tool ls
    [ "$status" -eq 0 ]
    [[ "$output" == *fzf* ]]
}

@test "tool fzf runs the repo's install script" {
    lbr tool fzf
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"fzf installed"* ]]
    [ -x ~/.fzf/bin/fzf ]
}

@test "menu shows services and commands, q quits" {
    tty_run $'q\n' bash "$LABBER"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"installed services:"* ]]
    [[ "$output" == *"$SVC"* ]]
    [[ "$output" == *"commands:"* ]]
}

# ── uninstall keeping the folder, clean ───────────────────────────────────────

@test "uninstall still works when the compose file is broken" {
    d="$LABBER_SERVICE_BASE/broken-svc"; mkdir -p "$d"
    printf 'services:\n  app:\n    image: busybox:1.37\n    command: sleep 3600\n' > "$d/docker-compose.yml"
    (cd "$d" && docker compose up -d >/dev/null 2>&1)
    [ -n "$(docker ps -q --filter label=com.docker.compose.project=broken-svc)" ]
    printf 'this is: [not valid\n' >> "$d/docker-compose.yml"
    # answers: remove containers + images? yes · delete the folder? yes
    tty_run $'y\ny\n' bash "$LABBER" broken-svc uninstall
    echo "$output"
    [[ "$output" == *"removing its containers by project label"* ]]
    [ -z "$(docker ps -aq --filter label=com.docker.compose.project=broken-svc)" ]
    [ ! -d "$d" ]
}

@test "uninstall can keep the service folder" {
    # answers: remove containers + images? yes · delete the folder? no
    tty_run $'y\nn\n' bash "$LABBER" "$SVC" uninstall
    echo "$output"
    [ -d "$SVC_DIR" ]
    [ -f "$SVC_DIR/.env" ]
    [ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$SVC")" ]
    [[ "$output" == *"service directory kept"* ]]
    # keeping the folder keeps the data: named volumes stay too
    [ -n "$(docker volume ls -q --filter "label=com.docker.compose.project=$SVC")" ]
    docker volume ls -q --filter "label=com.docker.compose.project=$SVC" | xargs -r docker volume rm >/dev/null
}

@test "clean: answering no changes nothing" {
    tty_run $'n\n' bash "$LABBER" clean
    [[ "$output" == *aborted* ]]
}

@test "clean: prunes unused Docker data" {
    docker create --name labber-test-unused busybox:1.37 >/dev/null
    tty_run $'y\n' bash "$LABBER" clean
    echo "$output"
    [[ "$output" == *"docker cleaned"* ]]
    ! docker inspect labber-test-unused >/dev/null 2>&1 || false
}
