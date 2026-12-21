#!/usr/bin/env ruby
# frozen_string_literal: true

require "yaml"

WORKFLOW_PATH = File.expand_path("../.github/workflows/check.yml", __dir__)

class WorkflowConfigError < StandardError; end

def fail_check(message)
  warn "workflow config: #{message}"
  exit 1
end

def load_workflow(path)
  YAML.load_file(path)
rescue Errno::ENOENT
  raise WorkflowConfigError, "#{path} does not exist"
rescue Psych::SyntaxError => error
  raise WorkflowConfigError, "invalid YAML: #{error.message}"
end

def mapping!(value, message)
  raise WorkflowConfigError, message unless value.is_a?(Hash)

  value
end

def step_list!(job_name, job)
  mapping!(job, "jobs.#{job_name} must be a mapping")
  steps = job["steps"]
  unless steps.is_a?(Array) && !steps.empty?
    raise WorkflowConfigError, "jobs.#{job_name}.steps must be a non-empty list"
  end

  steps.each_with_index do |step, index|
    mapping!(step, "jobs.#{job_name}.steps[#{index}] must be a mapping")
  end
end

def make_check_step?(step)
  step["run"].is_a?(String) && step["run"].strip == "make check"
end

def checkout_step?(step)
  step["uses"].is_a?(String) && step["uses"].start_with?("actions/checkout@")
end

def pinned_action_step?(step, action)
  step["uses"].is_a?(String) && step["uses"].match?(/\A#{Regexp.escape(action)}@[0-9a-f]{40}\z/)
end

def checkout_without_persisted_credentials?(step)
  return false unless checkout_step?(step)

  options = step["with"]
  options.is_a?(Hash) && options["persist-credentials"] == false
end

def checkout_with_safe_history_and_credentials?(step)
  return false unless checkout_without_persisted_credentials?(step)

  options = step["with"]
  options.is_a?(Hash) && options["fetch-depth"].is_a?(Integer) && options["fetch-depth"] >= 2
end

def markdownlint_install_step?(step)
  return false unless step["run"].is_a?(String)

  package = /markdownlint-cli2(?:@[A-Za-z0-9][A-Za-z0-9._-]*)?/
  step["run"].strip.match?(
    /\Anpm (?:install|i) (?:(?:--global|-g) #{package}|#{package} (?:--global|-g))(?: --ignore-scripts)?\z/
  )
end

def validate_permissions!(workflow, jobs)
  permissions = mapping!(workflow["permissions"], "permissions must be a mapping")
  unless permissions == { "contents" => "read" }
    raise WorkflowConfigError, "permissions must grant only contents: read"
  end

  jobs.each do |job_name, job|
    mapping!(job, "jobs.#{job_name} must be a mapping")
    next unless job.key?("permissions")

    raise WorkflowConfigError, "jobs.#{job_name} must not override permissions"
  end
end

def validate_concurrency!(workflow)
  concurrency = mapping!(workflow["concurrency"], "concurrency must be a mapping")
  unless concurrency == {
    "group" => "${{ github.workflow }}-${{ github.ref }}",
    "cancel-in-progress" => true
  }
    raise WorkflowConfigError,
          "concurrency must cancel superseded runs for the same workflow and ref"
  end
end

def validate_make_check_job_order!(jobs)
  make_check_locations = []

  jobs.each do |job_name, job|
    steps = step_list!(job_name, job)
    steps.each_with_index do |step, index|
      make_check_locations << [job_name, steps, index] if make_check_step?(step)
    end
  end

  unless make_check_locations.length == 1
    raise WorkflowConfigError, "must have exactly one canonical make check step"
  end

  job_name, steps, make_check_index = make_check_locations.first
  if jobs.fetch(job_name).key?("needs")
    raise WorkflowConfigError, "jobs.#{job_name} must not depend on other jobs"
  end

  if jobs.fetch(job_name).key?("if")
    raise WorkflowConfigError, "jobs.#{job_name} must run unconditionally"
  end

  make_check_step = steps[make_check_index]
  if make_check_step.key?("if")
    raise WorkflowConfigError,
          "jobs.#{job_name}.steps[#{make_check_index}] must run unconditionally"
  end

  if make_check_step.key?("continue-on-error") && make_check_step["continue-on-error"] != false
    raise WorkflowConfigError,
          "jobs.#{job_name}.steps[#{make_check_index}].continue-on-error must be omitted or false for the canonical make check step"
  end

  prior_steps = steps.first(make_check_index)
  prior_checkouts = prior_steps.select { |step| checkout_step?(step) }

  if prior_checkouts.empty?
    raise WorkflowConfigError, "jobs.#{job_name} must check out the repository before make check"
  end

  unless checkout_with_safe_history_and_credentials?(prior_checkouts.last)
    raise WorkflowConfigError,
          "jobs.#{job_name} last checkout before make check needs fetch-depth at least two and persisted credentials disabled"
  end

  unless prior_checkouts.all? { |step| checkout_without_persisted_credentials?(step) }
    raise WorkflowConfigError,
          "jobs.#{job_name} every checkout before make check must disable persisted credentials"
  end

  if prior_checkouts.any? { |step| step.fetch("with", {}).key?("repository") }
    raise WorkflowConfigError,
          "jobs.#{job_name} must check out the current repository before make check"
  end

  unless prior_checkouts.any? do |step|
           (!step.key?("if") || step["if"] == true) && checkout_with_safe_history_and_credentials?(step)
         end
    raise WorkflowConfigError,
          "jobs.#{job_name} needs an unconditional safe checkout before make check"
  end

  unless prior_steps.any? do |step|
           (!step.key?("if") || step["if"] == true) && markdownlint_install_step?(step)
         end
    raise WorkflowConfigError, "jobs.#{job_name} must install markdownlint-cli2 before make check"
  end

  timeout = jobs.fetch(job_name)["timeout-minutes"]
  unless timeout.is_a?(Integer) && timeout.positive? && timeout <= 15
    raise WorkflowConfigError,
          "jobs.#{job_name}.timeout-minutes must be an integer from 1 to 15"
  end
end

def unpinnable_action_ref?(uses)
  uses.start_with?("./") || uses.start_with?("docker://")
end

def validate_actions_pinned!(jobs)
  jobs.each do |job_name, job|
    step_list!(job_name, job).each do |step|
      uses = step["uses"]
      next unless uses.is_a?(String)
      next if unpinnable_action_ref?(uses)

      action = uses.split("@", 2).first
      next if pinned_action_step?(step, action)

      raise WorkflowConfigError, "jobs.#{job_name} must pin #{action} to a 40-character commit SHA"
    end
  end
end

def validate_workflow!(workflow)
  mapping!(workflow, "root must be a mapping")

  events = workflow.key?("on") ? workflow["on"] : workflow[true]
  mapping!(events, "on must be a mapping")

  pull_request = events["pull_request"]
  unless events.key?("pull_request") && (pull_request.nil? || pull_request == {})
    raise WorkflowConfigError, "pull_request must run without event, branch, or path filters"
  end

  push = mapping!(events["push"], "push must be a mapping")
  branches = push["branches"]
  unless branches.is_a?(Array) && branches.include?("main")
    raise WorkflowConfigError, "push.branches must include main"
  end
  if push.key?("paths") || push.key?("paths-ignore")
    raise WorkflowConfigError, "push must run without path filters"
  end

  if events.key?("pull_request_target")
    raise WorkflowConfigError, "must not use pull_request_target"
  end

  jobs = mapping!(workflow["jobs"], "jobs must be a non-empty mapping")
  raise WorkflowConfigError, "jobs must be a non-empty mapping" if jobs.empty?

  validate_concurrency!(workflow)
  validate_permissions!(workflow, jobs)
  validate_actions_pinned!(jobs)
  validate_make_check_job_order!(jobs)
end

if $PROGRAM_NAME == __FILE__
  begin
    validate_workflow!(load_workflow(WORKFLOW_PATH))
  rescue WorkflowConfigError => error
    fail_check(error.message)
  end
end
