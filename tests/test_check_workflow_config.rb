# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
require_relative "../tools/check_workflow_config"

class WorkflowConfigTest < Minitest::Test
  CHECKOUT = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
  SETUP_NODE = "actions/setup-node@820762786026740c76f36085b0efc47a31fe5020"
  SETUP_RUBY = "ruby/setup-ruby@95ef2b042f9d7a56d8268cba8559e2842e2ad01b"

  def valid_workflow
    {
      "on" => {
        "pull_request" => nil,
        "push" => { "branches" => ["main"] }
      },
      "concurrency" => {
        "group" => "${{ github.workflow }}-${{ github.ref }}",
        "cancel-in-progress" => true
      },
      "permissions" => { "contents" => "read" },
      "jobs" => {
        "check" => {
          "timeout-minutes" => 10,
          "steps" => [
            {
              "uses" => CHECKOUT,
              "with" => { "fetch-depth" => 2, "persist-credentials" => false }
            },
            { "uses" => SETUP_NODE },
            { "uses" => SETUP_RUBY },
            { "run" => "npm install --global markdownlint-cli2" },
            { "run" => "make check" }
          ]
        }
      }
    }
  end

  def assert_invalid(message)
    error = assert_raises(WorkflowConfigError) { validate_workflow!(yield) }
    assert_includes(error.message, message)
  end

  def test_accepts_checkout_and_markdownlint_before_make_check_in_same_job
    validate_workflow!(valid_workflow)
  end

  def test_rejects_continue_on_error_for_canonical_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][-1]["continue-on-error"] = true

    assert_invalid("continue-on-error must be omitted or false") { workflow }
  end

  def test_rejects_condition_that_skips_canonical_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][-1]["if"] = false

    assert_invalid("must run unconditionally") { workflow }
  end

  def test_rejects_job_condition_that_skips_canonical_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["if"] = false

    assert_invalid("must run unconditionally") { workflow }
  end

  def test_rejects_canonical_job_dependency_that_can_skip_check
    ["upstream", ["upstream"]].each do |dependency|
      workflow = valid_workflow
      workflow["jobs"]["upstream"] = { "steps" => [{ "run" => "exit 1" }] }
      workflow["jobs"]["check"]["needs"] = dependency

      assert_invalid("jobs.check must not depend on other jobs") { workflow }
    end
  end

  def test_requires_canonical_job_needs_key_to_be_absent
    [nil, []].each do |dependency|
      workflow = valid_workflow
      workflow["jobs"]["check"]["needs"] = dependency

      assert_invalid("jobs.check must not depend on other jobs") { workflow }
    end
  end

  def test_allows_other_job_to_depend_on_canonical_check
    workflow = valid_workflow
    workflow["jobs"]["followup"] = {
      "needs" => "check",
      "steps" => [{ "run" => "echo done" }]
    }

    validate_workflow!(workflow)
  end

  def test_accepts_literal_false_for_canonical_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][-1]["continue-on-error"] = false

    validate_workflow!(workflow)
  end

  def test_rejects_expression_for_continue_on_error_for_canonical_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][-1]["continue-on-error"] = "${{ fromJSON(env.continue) }}"

    assert_invalid("continue-on-error must be omitted or false") { workflow }
  end

  def test_load_workflow_reports_invalid_yaml_as_a_configuration_error
    Tempfile.create(["workflow", ".yml"]) do |file|
      file.write("jobs: [\n")
      file.flush

      error = assert_raises(WorkflowConfigError) { load_workflow(file.path) }
      assert_includes(error.message, "invalid YAML:")
    end
  end

  def test_rejects_checkout_after_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"] = [
      { "run" => "npm install --global markdownlint-cli2" },
      { "run" => "make check" },
      { "uses" => CHECKOUT }
    ]

    assert_invalid("must check out the repository before make check") { workflow }
  end

  def test_rejects_checkout_that_can_be_skipped
    [false, "${{ github.event_name == 'push' }}"].each do |condition|
      workflow = valid_workflow
      workflow["jobs"]["check"]["steps"][0]["if"] = condition

      assert_invalid("needs an unconditional safe checkout before make check") { workflow }
    end
  end

  def test_accepts_optional_checkout_after_unconditional_checkout
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"].insert(
      1,
      {
        "uses" => CHECKOUT,
        "if" => "${{ github.event_name == 'push' }}",
        "with" => { "fetch-depth" => 2, "persist-credentials" => false }
      }
    )

    validate_workflow!(workflow)
  end

  def test_rejects_optional_safe_checkout_after_shallow_unconditional_checkout
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][0]["with"]["fetch-depth"] = 1
    workflow["jobs"]["check"]["steps"].insert(
      1,
      {
        "uses" => CHECKOUT,
        "if" => "${{ github.event_name == 'push' }}",
        "with" => { "fetch-depth" => 2, "persist-credentials" => false }
      }
    )

    assert_invalid("needs an unconditional safe checkout before make check") { workflow }
  end

  def test_rejects_markdownlint_install_after_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"] = [
      {
        "uses" => CHECKOUT,
        "with" => { "fetch-depth" => 2, "persist-credentials" => false }
      },
      { "run" => "make check" },
      { "run" => "npm install --global markdownlint-cli2" }
    ]

    assert_invalid("must install markdownlint-cli2 before make check") { workflow }
  end

  def test_rejects_conditional_markdownlint_install
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][3]["if"] = false

    assert_invalid("must install markdownlint-cli2 before make check") { workflow }
  end

  def test_rejects_no_op_step_that_only_mentions_markdownlint
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][3]["run"] = "echo markdownlint-cli2 is installed"

    assert_invalid("must install markdownlint-cli2 before make check") { workflow }
  end

  def test_accepts_supported_npm_global_install_forms
    [
      "npm install --global markdownlint-cli2@0.23.2 --ignore-scripts",
      "npm install -g markdownlint-cli2@0.23.2",
      "npm i -g markdownlint-cli2",
      "npm install markdownlint-cli2@0.23.2 --global"
    ].each do |command|
      workflow = valid_workflow
      workflow["jobs"]["check"]["steps"][3]["run"] = command
      validate_workflow!(workflow)
    end
  end

  def test_rejects_non_install_commands_and_extra_shell_actions
    [
      "echo npm install --global markdownlint-cli2",
      "npm install --global markdownlint-cli2-extra",
      "npm install --global markdownlint-cli2 || true",
      "npm install --global markdownlint-cli2; echo done",
      "npm install --global markdownlint-cli2\nexit 0"
    ].each do |command|
      workflow = valid_workflow
      workflow["jobs"]["check"]["steps"][3]["run"] = command
      assert_invalid("must install markdownlint-cli2 before make check") { workflow }
    end
  end

  def test_rejects_checkout_only_in_another_job
    workflow = valid_workflow
    workflow["jobs"] = {
      "setup" => {
        "steps" => [
          { "uses" => CHECKOUT },
          { "run" => "npm install --global markdownlint-cli2" }
        ]
      },
      "validate" => {
        "steps" => [
          { "run" => "make check" }
        ]
      }
    }

    assert_invalid("must check out the repository before make check") { workflow }
  end

  def test_rejects_markdownlint_install_only_in_another_job
    workflow = valid_workflow
    workflow["jobs"] = {
      "setup" => {
        "steps" => [
          { "run" => "npm install --global markdownlint-cli2" }
        ]
      },
      "validate" => {
        "steps" => [
          {
            "uses" => CHECKOUT,
            "with" => { "fetch-depth" => 2, "persist-credentials" => false }
          },
          { "run" => "make check" }
        ]
      }
    }

    assert_invalid("must install markdownlint-cli2 before make check") { workflow }
  end

  def test_rejects_missing_canonical_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"] = [
      { "uses" => CHECKOUT },
      { "run" => "npm install --global markdownlint-cli2" },
      { "run" => "make check-github-config" }
    ]

    assert_invalid("must have exactly one canonical make check step") { workflow }
  end

  def test_rejects_multiple_canonical_make_check_steps
    workflow = valid_workflow
    workflow["jobs"]["extra"] = {
      "steps" => [
        { "uses" => CHECKOUT, "with" => { "fetch-depth" => 2 } },
        { "run" => "npm install --global markdownlint-cli2" },
        { "run" => "make check" }
      ]
    }

    assert_invalid("must have exactly one canonical make check step") { workflow }
  end

  def test_rejects_make_check_after_an_early_exit
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][-1]["run"] = "exit 0\nmake check"

    assert_invalid("must have exactly one canonical make check step") { workflow }
  end

  def test_rejects_pull_request_target_trigger
    workflow = valid_workflow
    workflow["on"]["pull_request_target"] = nil

    assert_invalid("must not use pull_request_target") { workflow }
  end

  def test_rejects_filtered_pull_request_trigger
    [
      { "paths" => ["docs/**"] },
      { "branches" => ["main"] },
      { "types" => ["opened"] }
    ].each do |filter|
      workflow = valid_workflow
      workflow["on"]["pull_request"] = filter

      assert_invalid("pull_request must run without event, branch, or path filters") { workflow }
    end
  end

  def test_rejects_push_path_filters_that_skip_main_branch_checks
    ["paths", "paths-ignore"].each do |filter|
      workflow = valid_workflow
      workflow["on"]["push"][filter] = ["docs/**"]

      assert_invalid("push must run without path filters") { workflow }
    end
  end

  def test_rejects_missing_concurrency
    workflow = valid_workflow
    workflow.delete("concurrency")

    assert_invalid("concurrency must be a mapping") { workflow }
  end

  def test_rejects_concurrency_for_another_workflow_or_ref
    workflow = valid_workflow
    workflow["concurrency"]["group"] = "markdownlint"

    assert_invalid("concurrency must cancel superseded runs for the same workflow and ref") { workflow }
  end

  def test_rejects_concurrency_that_keeps_superseded_runs
    workflow = valid_workflow
    workflow["concurrency"]["cancel-in-progress"] = false

    assert_invalid("concurrency must cancel superseded runs for the same workflow and ref") { workflow }
  end

  def test_rejects_non_read_contents_permission
    workflow = valid_workflow
    workflow["permissions"] = { "contents" => "write" }

    assert_invalid("permissions must grant only contents: read") { workflow }
  end

  def test_rejects_additional_top_level_permission
    workflow = valid_workflow
    workflow["permissions"]["id-token"] = "write"

    assert_invalid("permissions must grant only contents: read") { workflow }
  end

  def test_rejects_job_level_permission_override
    workflow = valid_workflow
    workflow["jobs"]["check"]["permissions"] = { "contents" => "write" }

    assert_invalid("jobs.check must not override permissions") { workflow }
  end

  def test_rejects_job_without_timeout
    workflow = valid_workflow
    workflow["jobs"]["check"].delete("timeout-minutes")

    assert_invalid("timeout-minutes must be an integer from 1 to 15") { workflow }
  end

  def test_rejects_excessive_job_timeout
    workflow = valid_workflow
    workflow["jobs"]["check"]["timeout-minutes"] = 30

    assert_invalid("timeout-minutes must be an integer from 1 to 15") { workflow }
  end

  def test_rejects_checkout_without_commit_history
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][0] = { "uses" => CHECKOUT }

    assert_invalid("last checkout before make check needs fetch-depth at least two") { workflow }
  end

  def test_rejects_checkout_that_persists_credentials
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][0]["with"].delete("persist-credentials")

    assert_invalid("last checkout before make check needs fetch-depth at least two") { workflow }
  end

  def test_rejects_checkout_of_another_repository_before_make_check
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][0]["with"]["repository"] = "someone/another-repo"

    assert_invalid("must check out the current repository") { workflow }
  end

  def test_rejects_checkout_with_non_mapping_options
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][0]["with"] = []

    assert_invalid("last checkout before make check needs fetch-depth at least two") { workflow }
  end

  def test_rejects_split_checkout_safety_requirements
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"].unshift(
      {
        "uses" => CHECKOUT,
        "with" => { "fetch-depth" => 2 }
      }
    )
    workflow["jobs"]["check"]["steps"][1]["with"]["fetch-depth"] = 1

    assert_invalid("last checkout before make check needs fetch-depth at least two") { workflow }
  end

  def test_rejects_shallow_checkout_after_safe_checkout
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"].insert(
      1,
      {
        "uses" => CHECKOUT,
        "with" => { "fetch-depth" => 1, "persist-credentials" => false }
      }
    )

    assert_invalid("last checkout before make check needs fetch-depth at least two") { workflow }
  end

  def test_rejects_additional_checkout_that_persists_credentials
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"].unshift(
      {
        "uses" => CHECKOUT,
        "with" => { "fetch-depth" => 2 }
      }
    )

    assert_invalid("every checkout before make check must disable persisted credentials") { workflow }
  end

  def test_rejects_unpinned_checkout_action
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][0]["uses"] = "actions/checkout@v7"

    assert_invalid("must pin actions/checkout to a 40-character commit SHA") { workflow }
  end

  def test_rejects_unpinned_setup_node_action
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][1]["uses"] = "actions/setup-node@v7"

    assert_invalid("must pin actions/setup-node to a 40-character commit SHA") { workflow }
  end

  def test_rejects_unpinned_third_party_action
    workflow = valid_workflow
    workflow["jobs"]["check"]["steps"][2]["uses"] = "ruby/setup-ruby@v1"

    assert_invalid("must pin ruby/setup-ruby to a 40-character commit SHA") { workflow }
  end
end
