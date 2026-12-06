require "yaml"

module Gitorules
  # Result of validating a config file.
  #
  # Errors fail the lint (exit 2). Warnings print to STDERR
  # but keep exit code 0.
  struct LintResult
    property errors : Array(String)
    property warnings : Array(String)

    def initialize(@errors : Array(String) = [] of String, @warnings : Array(String) = [] of String)
    end

    def clean? : Bool
      errors.empty?
    end
  end

  # Offline schema validator for `.gitorules.yml`.
  #
  # Checks rule values without calling the GitHub API. Every error
  # states what is wrong, where (file and key), and how to fix it.
  class Linter
    CHECK_RUNS_CMD        = "gh api repos/<org>/<repo>/commits/HEAD/check-runs --jq '.check_runs[].name'"
    VALID_RULE_FIELDS     = %w[merge squash rebase name pattern checks linear_history delete_branch]
    VALID_TOP_LEVEL       = %w[org repos rules orgs defaults scopes labels labels_sync workflows files settings]
    VALID_WORKFLOW_FIELDS = %w[source extra_steps extra_steps_anchor]
    MERGE_METHODS         = %w[merge squash rebase]
    # Text fields of `settings:`; every other known field is a boolean.
    SETTINGS_TEXT_FIELDS  = %w[description homepage topics]
    VALID_SETTINGS_FIELDS = %w[
      description homepage topics
      has_issues has_wiki has_projects has_discussions
      allow_merge_commit allow_squash_merge allow_rebase_merge
      allow_auto_merge delete_branch_on_merge allow_update_branch
    ]

    # Lints a config file. Prints errors and warnings.
    #
    # Returns 2 when errors are found, 0 otherwise. Warnings
    # do not affect the exit code.
    def self.lint_file(path : String, io : IO = STDOUT, err : IO = STDERR) : Int32
      content = File.read(path)
    rescue File::NotFoundError
      err.puts "Error in #{path}: file not found. Fix: create the file or pass --config PATH to an existing config."
      2
    rescue ex
      err.puts "Error in #{path}: cannot read file (#{ex.message}). Fix: check the path and file permissions."
      2
    else
      report_lint(lint_content(content, path), path, io, err)
    end

    # Prints the lint result and maps it to an exit code.
    private def self.report_lint(result : LintResult, path : String, io : IO, err : IO) : Int32
      result.warnings.each { |w| err.puts "Warning: #{w}" }
      return 0.tap { io.puts "OK: #{path} is valid" } if result.clean?

      result.errors.each { |e| err.puts "Error: #{e}" }
      2
    end

    # Validates YAML content and returns errors and warnings.
    #
    # The *path* argument is only used in messages so errors
    # point at the offending file and key.
    def self.lint_content(content : String, path : String = ".gitorules.yml") : LintResult
      errors = [] of String
      warnings = [] of String

      root = YAML.parse(content)
      unless hash = root.as_h?
        errors << "in #{path} at <root>: the config must be a YAML mapping. Fix: start the file with a key such as `rules:` or `scopes:`."
        return LintResult.new(errors, warnings)
      end

      str_map = lint_top_level_keys(hash, path, errors)
      lint_sections(str_map, content, path, errors, warnings)

      LintResult.new(errors, warnings)
    rescue ex : YAML::ParseException
      errors = ["in #{path}: the file is not valid YAML (#{ex.message}). Fix: check indentation and quoting, then retry."]
      LintResult.new(errors, [] of String)
    end

    # Runs each section check that is present, then the cross-section ones.
    private def self.lint_sections(str_map : Hash(String, YAML::Any), content : String, path : String, errors : Array(String), warnings : Array(String)) : Nil
      lint_rules_map(str_map["rules"], "rules", path, str_map["org"]?.try(&.as_s?), errors, warnings) if str_map["rules"]?
      lint_orgs(str_map["orgs"], path, errors, warnings) if str_map["orgs"]?
      lint_defaults(str_map["defaults"], path, errors, warnings) if str_map["defaults"]?
      lint_scopes(str_map["scopes"], path, errors, warnings) if str_map["scopes"]?
      lint_workflows_map(str_map["workflows"], "workflows", path, errors, warnings) if str_map["workflows"]?
      lint_settings(str_map["settings"], path, errors) if str_map["settings"]?

      lint_top_level_types(str_map, path, errors)
      lint_has_any_rules(str_map, path, errors)
      lint_consistency(content, path, errors, warnings)
    end

    # Rejects unknown top-level keys, then returns the mapping with string
    # keys so every later check can index it safely.
    private def self.lint_top_level_keys(hash : Hash(YAML::Any, YAML::Any), path : String, errors : Array(String)) : Hash(String, YAML::Any)
      keys = hash.keys.compact_map(&.as_s?)
      (keys - VALID_TOP_LEVEL).each do |key|
        errors << "in #{path} at #{key}: unknown top-level key `#{key}`. Fix: use one of #{VALID_TOP_LEVEL.join(", ")} or remove the key."
      end

      str_map = {} of String => YAML::Any
      hash.each do |k, v|
        if name = k.as_s?
          str_map[name] = v
        end
      end
      str_map
    end

    private def self.lint_top_level_types(str_map : Hash(String, YAML::Any), path : String, errors : Array(String)) : Nil
      if org = str_map["org"]?
        unless org.as_s?
          errors << "in #{path} at org: the organization name must be a string. Fix: use `org: myorg`."
        end
      end
      if repos = str_map["repos"]?
        lint_repo_list(repos, path, errors)
      end
    end

    private def self.lint_repo_list(repos : YAML::Any, path : String, errors : Array(String)) : Nil
      list = repos.as_a?
      unless list
        errors << "in #{path} at repos: the repository list must be an array. Fix: use a list such as `repos:\\n  - myrepo`."
        return
      end

      list.each_with_index do |entry, i|
        next if entry.as_s?
        errors << "in #{path} at repos[#{i}]: every entry must be a string. Fix: quote the name, e.g. `\"myrepo\"`."
      end
    end

    private def self.lint_has_any_rules(str_map : Hash(String, YAML::Any), path : String, errors : Array(String)) : Nil
      return if str_map["rules"]? || str_map["orgs"]? || str_map["defaults"]? || str_map["scopes"]? || str_map["workflows"]? || str_map["files"]? || str_map["labels"]? || str_map["settings"]?
      errors << "in #{path}: no rules found. Fix: add a `rules:` section, an `orgs:` section, or a `defaults:`/`scopes:` pair."
    end

    # Validates the `settings:` block.
    #
    # Unknown keys are errors, not warnings: a typo such as
    # `has_wiki:` spelled wrong would otherwise be silently ignored
    # while the user believes the setting is managed.
    private def self.lint_settings(settings : YAML::Any, path : String, errors : Array(String)) : Nil
      map = settings.as_h?
      unless map
        errors << "in #{path} at settings: must be a mapping. Fix: use `settings:\\n  description: \"...\"`."
        return
      end

      map.each do |k, v|
        field = k.as_s?
        next if field.nil?
        unless VALID_SETTINGS_FIELDS.includes?(field)
          errors << "in #{path} at settings.#{field}: unknown settings field `#{field}`. Fix: use one of #{VALID_SETTINGS_FIELDS.join(", ")} or remove the key."
          next
        end
        lint_settings_value(field, v, path, errors)
      end
    end

    private def self.lint_settings_value(field : String, value : YAML::Any, path : String, errors : Array(String)) : Nil
      case field
      when "description", "homepage"
        return if value.as_s?
        errors << "in #{path} at settings.#{field}: must be a string. Fix: quote the value."
      when "topics"
        return if value.as_a? && value.as_a?.try(&.all?(&.as_s?))
        errors << "in #{path} at settings.topics: must be a list of strings. Fix: use `topics:\\n  - cli`."
      else
        # `as_bool?` returns false for a YAML `false`, so truthiness
        # cannot decide this one: only a non-bool raw value is an error.
        return if value.raw.is_a?(Bool)
        errors << "in #{path} at settings.#{field}: must be true or false. Fix: use `#{field}: true` or remove the line."
      end
    end

    # Cross-checks required checks against synced workflow templates.
    #
    # Every exact check must be produced by a job in the scope
    # workflows. Missing checks become errors, extra jobs become
    # warnings. Scopes without workflows are skipped.
    private def self.lint_consistency(content : String, path : String, errors : Array(String), warnings : Array(String)) : Nil
      config = Config.from_yaml(content)
      base_dir = begin
        File.dirname(File.expand_path(path))
      rescue
        Dir.current
      end
      _, consistency_errors, consistency_warnings = Consistency.check_all(config, base_dir, path)
      errors.concat(consistency_errors)
      warnings.concat(consistency_warnings)
    rescue
      # Config parsing failed; schema errors already reported.
    end

    private def self.lint_orgs(orgs : YAML::Any, path : String, errors : Array(String), warnings : Array(String)) : Nil
      org_hash = orgs.as_h?
      unless org_hash
        errors << "in #{path} at orgs: expected a mapping of organization names. Fix: use `orgs:\\n  myorg:\\n    repos: [...]`."
        return
      end
      org_hash.each do |org_key, org_val|
        org_name = org_key.as_s? || "?"
        org_map = org_val.as_h?
        unless org_map
          errors << "in #{path} at orgs.#{org_name}: expected a mapping with `repos` and `rules`. Fix: indent `repos:` and `rules:` under the org name."
          next
        end
        lint_org_fields(org_map, org_name, path, errors, warnings)
      end
    end

    # The only fields an org block may carry.
    private def self.lint_org_fields(org_map : Hash(YAML::Any, YAML::Any), org_name : String, path : String, errors : Array(String), warnings : Array(String)) : Nil
      org_map.each do |k, v|
        case k.as_s?
        when "rules"
          lint_rules_map(v, "orgs.#{org_name}.rules", path, org_name, errors, warnings)
        when "workflows"
          lint_workflows_map(v, "orgs.#{org_name}.workflows", path, errors, warnings)
        end
      end
    end

    private def self.lint_defaults(defaults : YAML::Any, path : String, errors : Array(String), warnings : Array(String)) : Nil
      defaults_map = defaults.as_h?
      unless defaults_map
        errors << "in #{path} at defaults: expected a mapping. Fix: use `defaults:\\n  rules:\\n    default_branch:\\n      merge: only`."
        return
      end
      defaults_map.each do |k, v|
        name = k.as_s?
        next unless name == "rules"
        lint_rules_map(v, "defaults.rules", path, nil, errors, warnings)
      end
    end

    private def self.lint_scopes(scopes : YAML::Any, path : String, errors : Array(String), warnings : Array(String)) : Nil
      scopes_map = scopes.as_h?
      unless scopes_map
        errors << "in #{path} at scopes: expected a mapping of scope names. Fix: use `scopes:\\n  backend:\\n    repos: [org/repo]`."
        return
      end
      if scopes_map.empty?
        errors << "in #{path} at scopes: at least one scope is required. Fix: add a named scope with a `repos:` list."
      end
      scopes_map.each do |scope_key, scope_val|
        lint_scope(scope_key.as_s? || "?", scope_val, path, errors, warnings)
      end
    end

    # Validates one named scope entry.
    private def self.lint_scope(scope_name : String, scope_val : YAML::Any, path : String, errors : Array(String), warnings : Array(String)) : Nil
      scope_map = scope_val.as_h?
      unless scope_map
        errors << "in #{path} at scopes.#{scope_name}: expected a mapping with `repos` and optional `rules`. Fix: indent `repos:` under the scope name."
        return
      end
      lint_scope_fields(scope_map, scope_name, path, errors, warnings)
    end

    # Validates one scope body. `exclude`, `labels`, `workflows` and
    # `files` are reserved: they are parsed by their own resources.
    private def self.lint_scope_fields(scope_map : Hash(YAML::Any, YAML::Any), scope_name : String, path : String, errors : Array(String), warnings : Array(String)) : Nil
      scope_map.each do |k, v|
        field = k.as_s?
        case field
        when "rules"
          lint_rules_map(v, "scopes.#{scope_name}.rules", path, nil, errors, warnings)
        when "repos"
          unless v.as_a?
            errors << "in #{path} at scopes.#{scope_name}.repos: expected a list of repositories. Fix: use `repos:\\n      - org/repo`."
          end
        when nil, "exclude", "labels", "workflows", "files"
          # Reserved fields, no validation needed.
        else
          errors << "in #{path} at scopes.#{scope_name}.#{field}: unknown scope field `#{field}`. Fix: use `repos`, `exclude`, or `rules`, or remove the key."
        end
      end
    end

    # Validates a workflows mapping (top-level or per-org).
    #
    # Checks target allowlist, required `source`, known fields, and
    # the explicit `extra_steps` override model: the extra file must
    # exist, parse as a YAML step list, and reference an anchor marker
    # present in the base template. No silent full-file overrides exist.
    private def self.lint_workflows_map(node : YAML::Any, prefix : String, path : String, errors : Array(String), warnings : Array(String)) : Nil
      flows = node.as_h?
      unless flows
        errors << "in #{path} at #{prefix}: expected a mapping of workflow files. Fix: use `#{prefix}:\n  ci.yml:\n    source: templates/ci.yml`."
        return
      end
      if flows.empty?
        errors << "in #{path} at #{prefix}: at least one workflow entry is required. Fix: add e.g. `ci.yml:` with `source: templates/ci.yml`."
        return
      end
      flows.each do |key_any, val|
        key = key_any.as_s? || "?"
        lint_workflow_entry(val, "#{prefix}.#{key}", key, path, errors, warnings)
      end
    end

    private def self.lint_workflow_entry(node : YAML::Any, location : String, key : String, path : String, errors : Array(String), warnings : Array(String)) : Nil
      lint_workflow_target(key, location, path, errors)

      entry_map = node.as_h?
      unless entry_map
        errors << "in #{path} at #{location}: expected a mapping with `source`. Fix: use `#{location}:\n    source: templates/ci.yml`."
        return
      end

      fields = lint_entry_fields(entry_map, location, path, errors)
      source = lint_workflow_source(fields, key, location, path, errors)
      return unless source

      parsed_source = parse_lint_source(source, location, path, errors)
      return unless parsed_source

      base_content = lint_base_content(source, parsed_source, location, path, errors)
      lint_workflow_steps(fields, base_content, source, location, path, errors, warnings)
    end

    # Anchor and extra-steps checks, which only make sense once the base
    # template is known.
    private def self.lint_workflow_steps(fields : Hash(String, YAML::Any), base_content : String?, source : String, location : String, path : String, errors : Array(String), warnings : Array(String)) : Nil
      anchor = lint_workflow_anchor(fields, location, path, errors, warnings)
      return unless lint_workflow_extra_present?(fields, location, path, errors, warnings)

      extra = fields["extra_steps"]?.try(&.as_s?).try(&.strip) || ""
      lint_workflow_extra(extra, base_content, source, anchor, location, path, errors)
    end

    # Required `source` value, reported when missing or blank.
    private def self.lint_workflow_source(fields : Hash(String, YAML::Any), key : String, location : String, path : String, errors : Array(String)) : String?
      source = fields["source"]?.try(&.as_s?).try(&.strip)
      return source if source && !source.empty?

      errors << "in #{path} at #{location}.source: a template source is required. Fix: set `source: templates/#{key}` or `source: owner/repo@v1:path/to/file.yml`."
      nil
    end

    # Reads a local template, skipping remote sources (already pinned, so
    # a missing local file is not an error there).
    private def self.lint_base_content(source : String, parsed_source : TemplateSource, location : String, path : String, errors : Array(String)) : String?
      return if parsed_source.kind.remote?

      content = read_lint_file(source)
      if content.nil?
        errors << "in #{path} at #{location}.source: file not found '#{source}'. Fix: check the path relative to the current directory."
      end
      content
    end

    # String-keyed entry fields, with unknown field names reported.
    private def self.lint_entry_fields(entry_map : Hash(YAML::Any, YAML::Any), location : String, path : String, errors : Array(String)) : Hash(String, YAML::Any)
      fields = {} of String => YAML::Any
      entry_map.each do |k, v|
        if name = k.as_s?
          fields[name] = v
        end
      end

      (fields.keys - VALID_WORKFLOW_FIELDS).each do |field|
        errors << "in #{path} at #{location}.#{field}: unknown field `#{field}`. Fix: use one of #{VALID_WORKFLOW_FIELDS.join(", ")} or remove the line."
      end
      fields
    end

    # Parses a `source:` value, reporting the accepted forms on failure.
    private def self.parse_lint_source(source : String, location : String, path : String, errors : Array(String)) : TemplateSource?
      TemplateSource.parse(source)
    rescue ex : WorkflowError
      errors << "in #{path} at #{location}.source: #{ex.message}. Fix: use a local path or `owner/repo@ref:path`."
      nil
    end

    private def self.lint_workflow_target(key : String, location : String, path : String, errors : Array(String)) : Nil
      target = WorkflowResource.target_path(key)
      unless WorkflowResource.valid_target?(target)
        errors << "in #{path} at #{location}: invalid workflow target '#{key}'. Fix: use a `.github/workflows/*.yml` file name without subdirectories."
      end
    end

    private def self.lint_workflow_anchor(fields : Hash(String, YAML::Any), location : String, path : String, errors : Array(String), warnings : Array(String)) : String
      anchor_raw = fields["extra_steps_anchor"]?.try(&.as_s?)
      if fields.has_key?("extra_steps_anchor") && (anchor_raw.nil? || anchor_raw.strip.empty?)
        errors << "in #{path} at #{location}.extra_steps_anchor: the anchor name must be a non-empty string. Fix: remove the line to use the default `gitorules:extra-steps`."
      end
      if fields.has_key?("extra_steps_anchor") && !fields.has_key?("extra_steps")
        warnings << "in #{path} at #{location}.extra_steps_anchor: anchor is set but `extra_steps` is missing, so the anchor has no effect. Fix: add `extra_steps:` or remove the anchor line."
      end
      cleaned = anchor_raw.try(&.strip)
      if cleaned.nil? || cleaned.empty?
        WorkflowResource::EXTRA_STEPS_ANCHOR_DEFAULT
      else
        cleaned
      end
    end

    private def self.lint_workflow_extra_present?(fields : Hash(String, YAML::Any), location : String, path : String, errors : Array(String), warnings : Array(String)) : Bool
      return false unless fields.has_key?("extra_steps")
      extra_path = fields["extra_steps"]?.try(&.as_s?).try(&.strip)
      if extra_path.nil? || extra_path.empty?
        errors << "in #{path} at #{location}.extra_steps: the extra steps path must be a non-empty string. Fix: set `extra_steps: path/to/extra-steps.yml` or remove the line."
        return false
      end
      true
    end

    private def self.lint_workflow_extra(extra : String, base_content : String?, source : String, anchor : String, location : String, path : String, errors : Array(String)) : Nil
      extra_content = read_lint_file(extra)
      if extra_content.nil?
        errors << "in #{path} at #{location}.extra_steps: file not found '#{extra}'. Fix: check the path relative to the current directory."
        return
      end
      parsed = parse_lint_yaml(extra_content, location, path, extra, errors)
      return if parsed.nil?
      unless parsed.as_a?
        errors << "in #{path} at #{location}.extra_steps: file '#{extra}' must contain a YAML list of steps. Fix: start the file with '- name: ...'."
        return
      end

      lint_anchor_present(base_content, source, anchor, location, path, errors)
    end

    # The anchor marker must exist in the base template, otherwise the
    # extra steps would silently never be inserted.
    private def self.lint_anchor_present(base_content : String?, source : String, anchor : String, location : String, path : String, errors : Array(String)) : Nil
      base = base_content
      return unless base
      return if base.split("\n").any? { |line| WorkflowResource.anchor_line?(line, anchor) }

      errors << "in #{path} at #{location}.extra_steps: unknown anchor '#{anchor}' (marker '# #{anchor}' not found in '#{source}'). Fix: add the marker to the base template or fix `extra_steps_anchor`."
    end

    private def self.read_lint_file(path : String) : String?
      File.read(path)
    rescue
      nil
    end

    private def self.parse_lint_yaml(content : String, location : String, path : String, extra : String, errors : Array(String)) : YAML::Any?
      YAML.parse(content)
    rescue ex : YAML::ParseException
      errors << "in #{path} at #{location}.extra_steps: file '#{extra}' is not valid YAML (#{ex.message}). Fix: provide a YAML list starting with '- name: ...'."
      nil
    end

    private def self.lint_rules_map(node : YAML::Any, prefix : String, path : String, org : String?, errors : Array(String), warnings : Array(String)) : Nil
      rules_hash = node.as_h?
      unless rules_hash
        errors << "in #{path} at #{prefix}: expected a mapping of branch types. Fix: use `#{prefix}:\\n  default_branch:\\n    merge: only`."
        return
      end
      if rules_hash.empty?
        errors << "in #{path} at #{prefix}: at least one branch type is required. Fix: add e.g. `default_branch:` with `merge: only`."
      end
      rules_hash.each do |type_key, rule_val|
        type_name = type_key.as_s? || "?"
        lint_branch_rule(rule_val, "#{prefix}.#{type_name}", path, org, errors, warnings)
      end
    end

    # Validates one branch type entry.
    #
    # A merge method set to boolean `true` is an error: only the
    # string `"only"` is accepted. Unknown check names and glob
    # patterns produce warnings, never errors.
    private def self.lint_branch_rule(node : YAML::Any, location : String, path : String, org : String?, errors : Array(String), warnings : Array(String)) : Nil
      rule_map = node.as_h?
      unless rule_map
        errors << "in #{path} at #{location}: expected a mapping of rule fields. Fix: indent fields such as `merge: only` under the branch type."
        return
      end

      fields = lint_rule_fields(rule_map, location, path, errors)
      lint_merge_methods(fields, location, path, errors)
      lint_rule_strings(fields, location, path, errors)

      if checks = fields["checks"]?
        lint_checks(checks, location, path, org, errors, warnings)
      end

      lint_pending_fields(fields, location, path, warnings)
    end

    # String-keyed rule fields, with unknown field names reported.
    private def self.lint_rule_fields(rule_map : Hash(YAML::Any, YAML::Any), location : String, path : String, errors : Array(String)) : Hash(String, YAML::Any)
      fields = {} of String => YAML::Any
      rule_map.each do |k, v|
        if name = k.as_s?
          fields[name] = v
        end
      end

      (fields.keys - VALID_RULE_FIELDS).each do |field|
        errors << "in #{path} at #{location}.#{field}: unknown field `#{field}`. Fix: use one of #{VALID_RULE_FIELDS.join(", ")} or remove the line."
      end
      fields
    end

    private def self.lint_merge_methods(fields : Hash(String, YAML::Any), location : String, path : String, errors : Array(String)) : Nil
      MERGE_METHODS.each do |method|
        next unless fields.has_key?(method)
        value = fields[method]
        found = value.as_s? || value.raw.inspect
        next if found == "only"
        next if value.as_s?.nil? && value.raw.nil?

        errors << "in #{path} at #{location}.#{method}: found #{found.inspect}, but merge methods must be the string `\"only\"`. Fix: use `#{method}: only` to allow only #{method_label(method)}, or remove the line to allow all methods."
      end

      only = MERGE_METHODS.select { |m| fields[m]?.try(&.as_s?) == "only" }
      return unless only.size > 1

      errors << "in #{path} at #{location}: conflicting merge methods (#{only.map { |m| "#{m}: only" }.join(" + ")}). Fix: keep only one merge method set to `only`, or remove all three to allow every method."
    end

    private def self.lint_rule_strings(fields : Hash(String, YAML::Any), location : String, path : String, errors : Array(String)) : Nil
      if pattern = fields["pattern"]?
        unless pattern.as_s?
          errors << "in #{path} at #{location}.pattern: the branch pattern must be a string. Fix: quote it, e.g. `pattern: \"v*\"`."
        end
      end

      if name = fields["name"]?
        unless name.as_s?
          errors << "in #{path} at #{location}.name: the display name must be a string. Fix: quote it, e.g. `name: \"Main branch\"`."
        end
      end
    end

    private def self.lint_pending_fields(fields : Hash(String, YAML::Any), location : String, path : String, warnings : Array(String)) : Nil
      if fields["linear_history"]?.try(&.as_bool?) == true
        warnings << "in #{path} at #{location}.linear_history: this field is not enforced yet and will be ignored. Fix: remove the line or keep it as documentation."
      end

      if fields["delete_branch"]?.try(&.as_bool?) == true
        warnings << "in #{path} at #{location}.delete_branch: this field is not enforced yet and will be ignored. Fix: remove the line or keep it as documentation."
      end
    end

    private def self.lint_checks(node : YAML::Any, location : String, path : String, org : String?, errors : Array(String), warnings : Array(String)) : Nil
      list = node.as_a?
      unless list
        errors << "in #{path} at #{location}.checks: expected a list of check names. Fix: use e.g. `checks:\\n      - \"CI / build\"`."
        return
      end
      if list.empty?
        errors << "in #{path} at #{location}.checks: the list must not be empty. Fix: add at least one check name or remove the `checks:` line."
      end
      list.each_with_index do |entry, i|
        lint_check_entry(entry, i, location, path, org, errors, warnings)
      end
    end

    # One check name: type and blankness are errors, a glob or a name
    # without " / " is only a warning because both can still match.
    private def self.lint_check_entry(entry : YAML::Any, i : Int32, location : String, path : String, org : String?, errors : Array(String), warnings : Array(String)) : Nil
      text = entry.as_s?
      text = lint_check_text(entry, text, i, location, path, errors)
      return unless text

      if glob_check?(text)
        warnings << "in #{path} at #{location}.checks[#{i}] (#{text.inspect}): glob patterns are matched locally and are skipped when creating branch rules. Fix: keep the pattern for matching, or replace it with exact names from #{CHECK_RUNS_CMD}."
        return
      end
      return if text.includes?("/")

      hint = org ? " For this config, replace <org> with `#{org}` and <repo> with one of its repositories." : ""
      warnings << "in #{path} at #{location}.checks[#{i}] (#{text.inspect}): this does not look like a GitHub check name (expected \"Workflow / job\"). Fix: verify the name with #{CHECK_RUNS_CMD}.#{hint}"
    end

    # Rejects non-string and blank check names, returning the usable text.
    private def self.lint_check_text(entry : YAML::Any, text : String?, i : Int32, location : String, path : String, errors : Array(String)) : String?
      unless text
        errors << "in #{path} at #{location}.checks[#{i}]: every check name must be a string. Fix: quote the name, e.g. `\"CI / build\"`."
        return
      end
      return text unless text.strip.empty?

      errors << "in #{path} at #{location}.checks[#{i}]: check names must not be blank. Fix: remove the entry or use a real check name."
      nil
    end

    private def self.method_label(method : String) : String
      case method
      when "merge"  then "merge commits"
      when "squash" then "squash merges"
      when "rebase" then "rebase merges"
      else               "#{method} merges"
      end
    end

    def self.glob_check?(text : String) : Bool
      text.includes?('*') || text.includes?('?') || text.includes?('[')
    end
  end

  # Converts a legacy `org`/`repos`/`rules` (or `orgs`) config
  # into the `defaults`/`scopes` shape.
  #
  # Prints to STDOUT by default and only overwrites the source
  # file when *in_place* is true.
  class Migrator
    # Migrates the file at *path*.
    #
    # Returns 0 on success, 2 on read, parse, or schema errors.
    def self.migrate_file(path : String, in_place : Bool = false, io : IO = STDOUT, err : IO = STDERR, dry_run : Bool = false) : Int32
      content = File.read(path)
    rescue File::NotFoundError
      err.puts "Error in #{path}: file not found. Fix: create the file or pass --config PATH to an existing config."
      2
    rescue ex
      err.puts "Error in #{path}: cannot read file (#{ex.message}). Fix: check the path and file permissions."
      2
    else
      migrated = migrate_or_report(content, path, err)
      return 2 unless migrated

      write_migrated(path, migrated, in_place, io, err, dry_run)
    end

    # Writes in place with a confirmation, or streams to STDOUT.
    # *dry_run* skips the file write but still prints the migrated config.
    private def self.write_migrated(path : String, migrated : String, in_place : Bool, io : IO, err : IO, dry_run : Bool = false) : Int32
      unless in_place
        io.puts migrated
        return 0
      end

      if dry_run
        err.puts "Dry run: #{path} would be migrated to defaults/scopes shape (not written)."
        return 0
      end

      File.write(path, migrated)
      err.puts "Migrated #{path} to defaults/scopes shape."
      0
    end

    # Converts the content, printing the failure and returning nil so the
    # caller maps it to exit code 2.
    private def self.migrate_or_report(content : String, path : String, err : IO) : String?
      migrate_content(content)
    rescue ex : YAML::ParseException
      err.puts "Error in #{path}: the file is not valid YAML (#{ex.message}). Fix: check indentation and quoting, then retry."
      nil
    rescue ex : ArgumentError
      err.puts "Error: #{ex.message}"
      nil
    end

    # Converts legacy YAML text to the new shape.
    #
    # Single-org input (`org` + `repos` + `rules`) moves shared
    # rules to `defaults` and repositories to `scopes.main`.
    # Multi-org input (`orgs`) becomes one scope per org.
    # Input already using `scopes` is returned unchanged.
    def self.migrate_content(content : String) : String
      root = YAML.parse(content)
      top = root.as_h? || raise ArgumentError.new("nothing to migrate: the config must be a YAML mapping with `org`/`repos`/`rules` or `orgs`.")
      str_map = {} of String => YAML::Any
      top.each do |k, v|
        str_map[k.as_s] = v if k.as_s?
      end

      if str_map.has_key?("scopes")
        return content.ends_with?("\n") ? content : content + "\n"
      end

      if orgs = str_map["orgs"]?
        return migrate_orgs(orgs)
      end

      migrate_single_org(str_map)
    end

    private def self.migrate_orgs(orgs : YAML::Any) : String
      org_hash = orgs.as_h? || raise ArgumentError.new("nothing to migrate: `orgs` must map organization names to `{repos, rules}`.")
      if org_hash.empty?
        raise ArgumentError.new("nothing to migrate: `orgs` is empty. Fix: add at least one organization with `repos` and `rules`.")
      end

      builder = IO::Memory.new
      builder.puts "# Migrated to defaults/scopes shape."
      builder.puts "# Each organization became one scope; scope rules override defaults per field."
      builder.puts "scopes:"
      org_hash.each do |org_key, org_val|
        append_org_scope(builder, org_key, org_val)
      end
      builder.to_s
    end

    # Emits one org as a scope: repo list (globbed when absent) plus rules
    # that differ from defaults.
    private def self.append_org_scope(builder : IO, org_key : YAML::Any, org_val : YAML::Any) : Nil
      org_name = org_key.as_s? || raise ArgumentError.new("nothing to migrate: every `orgs` key must be a string organization name.")
      org_map = org_val.as_h? || raise ArgumentError.new("nothing to migrate: `orgs.#{org_name}` must be a mapping with `repos` and `rules`.")
      org_fields = string_key_map(org_map)

      repos = full_repo_names(org_fields["repos"]?, org_name)
      rules_node = org_fields["rules"]?

      builder.puts "  #{org_name}:"
      append_repo_list(builder, repos.empty? ? ["#{org_name}/*"] : repos, "    ")
      append_rules_section(builder, rules_node, "    ")
    end

    private def self.append_repo_list(builder : IO, repos : Array(String), indent : String) : Nil
      builder.puts "#{indent}repos:"
      repos.each { |r| builder.puts "#{indent}  - #{r}" }
    end

    # Writes `rules:` only when the node is a non-empty mapping.
    private def self.append_rules_section(builder : IO, rules_node : YAML::Any?, indent : String) : Nil
      rules_hash = rules_node.try(&.as_h?)
      return if rules_hash.nil? || rules_hash.empty?

      builder.puts "#{indent}rules:"
      append_rules(builder, rules_hash, "#{indent}  ")
    end

    private def self.migrate_single_org(str_map : Hash(String, YAML::Any)) : String
      org = str_map["org"]?.try(&.as_s?)
      repos_node = str_map["repos"]?
      rules_node = str_map["rules"]?

      unless org || repos_node || rules_node
        raise ArgumentError.new("nothing to migrate: expected legacy `org`/`repos`/`rules` keys. Fix: add e.g. `org: myorg` with `repos:` and `rules:`.")
      end

      repos = single_org_repos(repos_node, org)

      builder = IO::Memory.new
      builder.puts "# Migrated to defaults/scopes shape."
      builder.puts "# Shared rules live in defaults; scopes.main selects the repositories."
      append_defaults(builder, rules_node)
      builder.puts "scopes:"
      builder.puts "  main:"
      append_repo_list(builder, repos, "    ")
      builder.to_s
    end

    # Emits `defaults:` with the shared rules placed one level in.
    private def self.append_defaults(builder : IO, rules_node : YAML::Any?) : Nil
      rules_hash = rules_node.try(&.as_h?)
      return if rules_hash.nil? || rules_hash.empty?

      builder.puts "defaults:"
      builder.puts "  rules:"
      append_rules(builder, rules_hash, "    ")
    end

    # Repository list for a single-org config: explicit names win, `org`
    # alone becomes an owner wildcard, and neither is an error.
    private def self.single_org_repos(repos_node : YAML::Any?, org : String?) : Array(String)
      repos = full_repo_names(repos_node, org)
      repos = ["#{org}/*"] if repos.empty? && org
      return repos unless repos.empty?

      raise ArgumentError.new("nothing to migrate: no repositories found. Fix: add `repos:` with at least one `org/name` entry, or `org:` for discovery.")
    end

    private def self.string_key_map(node : Hash(YAML::Any, YAML::Any)) : Hash(String, YAML::Any)
      result = {} of String => YAML::Any
      node.each do |k, v|
        result[k.as_s] = v if k.as_s?
      end
      result
    end

    # Expands short repo names against *org*, keeping full names as-is and
    # dropping duplicates and blanks.
    private def self.full_repo_names(node : YAML::Any?, org : String?) : Array(String)
      list = node.try(&.as_a?) || [] of YAML::Any
      names = Set(String).new
      list.each do |entry|
        short = entry.as_s?.try(&.strip)
        next if short.nil? || short.empty?

        names << (short.includes?("/") ? short : (org ? "#{org}/#{short}" : short))
      end
      names.to_a
    end

    private def self.append_rules(builder : IO, rules_hash : Hash(YAML::Any, YAML::Any), indent : String) : Nil
      nested = indent + "  "
      rules_hash.each do |type_key, rule_val|
        type_name = type_key.as_s? || next
        builder.puts "#{indent}#{type_name}:"
        rule_map = rule_val.as_h?
        unless rule_map
          builder.puts "#{nested}merge: only"
          next
        end
        append_rule_fields(builder, rule_map, nested)
      end
    end

    private def self.append_rule_fields(builder : IO, rule_map : Hash(YAML::Any, YAML::Any), indent : String) : Nil
      order = %w[merge squash rebase pattern name checks linear_history delete_branch]
      fields = string_key_map(rule_map)
      order.each do |field|
        next unless fields.has_key?(field)
        append_known_field(builder, fields[field], field, indent)
      end
      append_extra_fields(builder, fields, order, indent)
    end

    private def self.append_known_field(builder : IO, value : YAML::Any, field : String, indent : String) : Nil
      case field
      when "checks"
        append_checks(builder, value, indent)
      when "merge", "squash", "rebase", "pattern", "name"
        text = value.as_s? || return
        emitted = field == "pattern" || field == "name" || text != "only" ? text.inspect : "only"
        builder.puts "#{indent}#{field}: #{emitted}"
      when "linear_history", "delete_branch"
        bool = value.as_bool?
        builder.puts "#{indent}#{field}: #{bool}" unless bool.nil?
      end
    end

    private def self.append_checks(builder : IO, value : YAML::Any, indent : String) : Nil
      checks = value.as_a? || return
      builder.puts "#{indent}checks:"
      checks.each do |check|
        text = check.as_s? || next
        builder.puts "#{indent}  - #{text.inspect}"
      end
    end

    private def self.append_extra_fields(builder : IO, fields : Hash(String, YAML::Any), order : Array(String), indent : String) : Nil
      (fields.keys - order).each do |field|
        raw = fields[field].raw
        case raw
        when String
          builder.puts "#{indent}#{field}: #{raw.inspect}"
        when Bool, Int64, Float64
          builder.puts "#{indent}#{field}: #{raw}"
        end
      end
    end
  end
end
