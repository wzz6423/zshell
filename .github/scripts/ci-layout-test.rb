#!/usr/bin/env ruby
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'yaml'
require 'json'

class CiLayoutTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)

  def test_only_skip_gates_use_sparse_checkouts
    manifest = JSON.parse(File.read(File.join(ROOT, '.github/ci-skip.json')))

    manifest.fetch('workflows').each do |entry|
      workflow_jobs(entry.fetch('file')).each do |id, job|
        checkout = job.fetch('steps', []).find { |step| step.fetch('uses', '').start_with?('actions/checkout@') }
        next unless checkout

        options = checkout.fetch('with')
        assert_equal false, options.fetch('persist-credentials'), entry.fetch('name')
        if id == 'gate'
          assert_equal '.github', options.fetch('sparse-checkout'), entry.fetch('name')
        else
          refute options.key?('sparse-checkout'), "#{entry.fetch('name')}/#{id} needs the full source tree"
        end
      end
    end
  end

  def test_workflow_lint_and_security_audit_still_run_after_script_failures
    steps = workflow_jobs('ci-lint.yml').fetch('scripts').fetch('steps')

    ['Run actionlint', 'Run zizmor'].each do |name|
      step = steps.find { |candidate| candidate['name'] == name }
      refute_nil step, name
      assert_equal '${{ !cancelled() }}', step.fetch('if'), name
      refute step.fetch('continue-on-error', false), name
    end
    audit = steps.find { |step| step['name'] == 'Run zizmor' }.fetch('with')
    assert_equal '.github/workflows', audit.fetch('inputs')
    assert_equal 'workflows', audit.fetch('collect')
    zizmor_config = YAML.load_file(File.join(ROOT, '.github/zizmor.yml'))
    assert_equal({ 'self-repository' => { 'disable' => true } }, zizmor_config.fetch('rules'))
    assert steps.any? { |step| step['run'] == 'ruby .github/scripts/ci-layout-test.rb' }
  end

  def test_pull_request_check_is_read_only_and_writes_run_on_the_default_branch
    check = YAML.load_file(File.join(ROOT, '.github/workflows/pr-automation.yml'))
    updates = YAML.load_file(File.join(ROOT, '.github/workflows/pr-updates.yml'))
    assert_equal %w[opened edited labeled unlabeled reopened synchronize ready_for_review closed],
                 check.dig(true, 'pull_request', 'types')
    assert_equal 'PR #${{ github.event.number }} ${{ github.event.action }}', check.fetch('run-name')
    assert_equal({ 'contents' => 'read', 'pull-requests' => 'read' }, check.fetch('permissions'))
    job = check.dig('jobs', 'automate')
    assert_equal 'PR Automation', job.fetch('name')
    refute job.key?('permissions')
    assert job.fetch('steps').any? { |step| step['name'] == 'Verify AI co-authorship' }
    assert_equal [check.fetch('name')], updates.dig(true, 'workflow_run', 'workflows')
    assert_equal ['completed'], updates.dig(true, 'workflow_run', 'types')
    assert_includes updates.dig('jobs', 'resolve', 'if'), "github.event.workflow_run.event == 'pull_request'"
    assert_includes updates.dig('jobs', 'resolve', 'if'), "github.event.workflow_run.path == '.github/workflows/pr-automation.yml'"
    %w[labels project welcome refresh-skip].each do |name|
      assert_equal 'resolve', updates.dig('jobs', name, 'needs')
    end
    %w[pr-automation pr-updates project-automation contributor-welcome ci-skip].each do |name|
      workflow = YAML.load_file(File.join(ROOT, '.github/workflows', "#{name}.yml"))
      refute workflow.fetch(true).key?('pull_request_target')
      workflow.fetch('jobs').each_value do |task|
        Array(task['steps']).each do |step|
          next unless step['uses']

          assert step['uses'].start_with?('actions/checkout@')
          assert_includes step.dig('with', 'ref'), 'github.event.repository.default_branch'
          assert_equal false, step.dig('with', 'persist-credentials')
        end
      end
    end
  end

  def test_dependency_review_pin_uses_a_precise_release_comment
    file = 'dependency-review.yml'
    steps = workflow_jobs(file).fetch('review').fetch('steps')
    uses = steps.find { |step| step.fetch('uses', '').start_with?('actions/dependency-review-action@') }.fetch('uses')

    assert_match %r{\Aactions/dependency-review-action@[0-9a-f]{40}\z}, uses
    source = File.read(File.join(ROOT, '.github/workflows', file))
    assert_match /^\s+- uses: #{Regexp.escape(uses)} +# v\d+\.\d+\.\d+\s*$/, source,
                 'The pinned dependency review action needs a complete release version, since major tags can advance.'
  end

  def test_release_shell_and_updater_checks_still_run_after_typescript_failures
    job = workflow_jobs('release-scripts.yml').fetch('typecheck')
    steps = job.fetch('steps')

    assert_equal 'macos-26', job.fetch('runs-on')
    ['Syntax check release and build scripts', 'Check the dev icon generator',
     'Test updater architecture and fallback behavior'].each do |name|
      step = steps.find { |candidate| candidate['name'] == name }
      refute_nil step, name
      assert_equal '${{ !cancelled() }}', step.fetch('if'), name
      refute step.fetch('continue-on-error', false), name
    end
    cleanup = steps.last
    assert_equal 'always()', cleanup.fetch('if')
    assert_includes cleanup.fetch('run'), 'mac/node_modules'
    assert_includes cleanup.fetch('run'), 'mac/scripts/__pycache__'
  end

  def test_remote_protocol_and_release_regressions_are_independent_on_both_platforms
    jobs = workflow_jobs('remote-sessions.yml')
    protocol = jobs.fetch('protocol')
    server = jobs.fetch('server')

    [protocol, server].each do |job|
      assert_equal 'gate', job.fetch('needs')
      assert_equal false, job.fetch('strategy').fetch('fail-fast')
      assert_equal %w[Linux macOS], job.fetch('strategy').fetch('matrix').fetch('include').map { |entry| entry.fetch('platform') }
      assert_equal 'always()', job.fetch('steps').last.fetch('if')
    end
    assert_equal protocol.fetch('if'), server.fetch('if')
    assert_equal protocol.fetch('strategy'), server.fetch('strategy')
    protocol_commands = protocol.fetch('steps').filter_map { |step| step['run'] }.join("\n")
    server_commands = server.fetch('steps').filter_map { |step| step['run'] }.join("\n")
    assert_includes protocol_commands, 'cargo test --locked --manifest-path remote/Cargo.toml'
    assert_includes server_commands, 'cargo build --locked --release --manifest-path remote/Cargo.toml'
    assert_includes server_commands, 'remote/tests/test_cli.py'
    assert_includes server_commands, '--require-other-uid'
    assert_includes server_commands, 'remote/tests/test_agents.py'
    assert_includes server_commands, 'remote/tests/test_shared_codex.py'
    assert_includes server_commands, 'remote/tests/test_tailscale_lookup.py'
    refute_includes protocol_commands, 'cargo build --locked --release'
    refute_includes server_commands, 'cargo test'
  end

  def test_root_changelog_triggers_website_deployment
    workflow = YAML.load_file(File.join(ROOT, '.github/workflows/web-pages.yml'))
    triggers = workflow['on'] || workflow[true]
    push = triggers.fetch('push')

    assert_includes push.fetch('branches'), 'main'
    assert_includes push.fetch('paths'), 'CHANGELOG.md'
  end

  def test_website_ci_runs_tests_after_build_artifact_verification
    steps = workflow_jobs('web-ci.yml').fetch('build').fetch('steps')
    verification = steps.index { |step| step['name'] == 'Verify build artifacts' }
    tests = steps.index { |step| step['name'] == 'Run website tests' }
    upload = steps.index { |step| step['name'] == 'Upload the prerendered site' }

    refute_nil verification
    refute_nil tests
    refute_nil upload
    assert_operator tests, :>, verification
    assert_operator upload, :>, tests
    test_step = steps.fetch(tests)
    assert_equal 'web', test_step.fetch('working-directory')
    assert_equal 'bun test', test_step.fetch('run')
  end

  def test_swift_analysis_preserves_the_query_suite_and_arm_app_build
    jobs = workflow_jobs('macos-app.yml')
    codeql = jobs.fetch('codeql')
    init = codeql.fetch('steps').find { |step| step.fetch('uses', '').start_with?('github/codeql-action/init@') }

    assert_equal 'macos-26', codeql.fetch('runs-on')
    assert_equal 'macos-26', jobs.fetch('app-smoke').fetch('runs-on')
    assert_equal 'swift', init.fetch('with').fetch('languages')
    assert_equal 'manual', init.fetch('with').fetch('build-mode')
    assert_equal 'security-and-quality', init.fetch('with').fetch('queries')
    build_step = codeql.fetch('steps').find { |step| step['name'] == 'Build for analysis' }
    cleanup_step = codeql.fetch('steps').find { |step| step['name'] == 'Remove build artifacts' }
    build = build_step.fetch('run')
    assert_includes build, '-project mac/zshell.xcodeproj'
    assert_includes build, '-scheme zshell'
    assert_includes build, '-configuration Debug'
    assert_includes build, 'set -euo pipefail'
    assert_includes build, 'tee "$BUILD_LOG"'
    assert_includes build, 'The Xcode build system has crashed'
    assert_includes build, '::warning::'
    assert_includes build, 'exit "$status"'
    refute_includes build, '${{'
    assert_equal '${{ runner.temp }}/codeql-xcodebuild.log', build_step.fetch('env').fetch('BUILD_LOG')
    assert_equal 3, build.scan(/\brun_xcodebuild\b/).length
    assert_equal 'always()', cleanup_step.fetch('if')
    assert_equal '${{ runner.temp }}/codeql-xcodebuild.log', cleanup_step.fetch('env').fetch('BUILD_LOG')
    assert_includes cleanup_step.fetch('run'), '"$BUILD_LOG"'
    refute_includes cleanup_step.fetch('run'), '${{'

    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, 'bin')
      Dir.mkdir(bin_dir)
      stub = File.join(bin_dir, 'xcodebuild')
      calls_file = File.join(dir, 'calls')
      derived_data = File.join(dir, 'derived')
      build_log = File.join(dir, 'codeql-xcodebuild.log')
      File.write(stub, <<~SH)
        #!/bin/sh
        count=0
        [ -f "#{calls_file}" ] && count=$(cat "#{calls_file}")
        count=$((count + 1))
        printf '%s' "$count" > "#{calls_file}"
        if [ "$FAKE_MODE" = "crash-then-pass" ] && [ "$count" -eq 1 ]; then
          echo "error: unexpected service error: The Xcode build system has crashed. Build again to continue."
          exit 65
        fi
        if [ "$FAKE_MODE" = "crash-twice" ]; then
          echo "error: unexpected service error: The Xcode build system has crashed. Build again to continue."
          exit 65
        fi
        if [ "$FAKE_MODE" = "other-failure" ]; then
          echo "error: compile failed"
          exit 42
        fi
        exit 0
      SH
      File.chmod(0o755, stub)

      run_stub = lambda do |mode|
        File.delete(calls_file) if File.exist?(calls_file)
        File.delete(build_log) if File.exist?(build_log)
        env = {
          'PATH' => "#{bin_dir}:#{ENV.fetch('PATH')}",
          'DERIVED_DATA' => derived_data,
          'BUILD_LOG' => build_log,
          'FAKE_MODE' => mode
        }
        out, err, status = Open3.capture3(env, 'bash', '-c', build)
        calls = File.exist?(calls_file) ? File.read(calls_file).to_i : 0
        [out, err, status.exitstatus, calls]
      end

      _out, _err, code, calls = run_stub.call('pass')
      assert_equal 0, code
      assert_equal 1, calls

      out, _err, code, calls = run_stub.call('crash-then-pass')
      assert_equal 0, code
      assert_equal 2, calls
      assert_includes out, '::warning::'

      _out, _err, code, calls = run_stub.call('crash-twice')
      assert_equal 65, code
      assert_equal 2, calls

      out, _err, code, calls = run_stub.call('other-failure')
      assert_equal 42, code
      assert_equal 1, calls
      refute_includes out, '::warning::'
    end
  end

  def test_javascript_codeql_ignores_vendored_sparkle_dsym_relocations
    codeql = workflow_jobs('web-ci.yml').fetch('codeql')
    init = codeql.fetch('steps').find { |step| step.fetch('uses', '').start_with?('github/codeql-action/init@') }

    assert_equal 'javascript-typescript', init.fetch('with').fetch('languages')
    assert_equal 'none', init.fetch('with').fetch('build-mode')
    assert_equal 'security-and-quality', init.fetch('with').fetch('queries')
    config_file = init.fetch('with').fetch('config-file')
    assert_equal './.github/codeql/codeql-js-config.yml', config_file
    full_path = File.join(ROOT, config_file)
    assert File.file?(full_path), "Missing CodeQL config file: #{config_file}"
    config = YAML.load_file(full_path)
    assert_includes config.fetch('paths-ignore'), 'mac/Vendor/Sparkle/**/*.dSYM/**'
  end

  private

  def workflow_jobs(file)
    YAML.load_file(File.join(ROOT, '.github/workflows', file)).fetch('jobs')
  end
end
