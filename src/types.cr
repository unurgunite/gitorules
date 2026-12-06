require "json"
require "yaml"

# Supported merge methods for pull requests.
enum MergeMethod
  Merge
  Squash
  Rebase
end

# A single rule within a GitHub ruleset.
#
# Represents one enforcement rule such as `deletion`, `pull_request`,
# or `required_status_checks`. Parameters vary by rule type.
struct Rule
  include JSON::Serializable

  # Rule type identifier (e.g. "deletion", "pull_request", "required_status_checks").
  property type : String
  # Rule-specific parameters as a free-form JSON hash.
  property parameters : Hash(String, JSON::Any)?

  def initialize(@type : String, @parameters : Hash(String, JSON::Any)? = nil)
  end
end

# A complete GitHub ruleset with conditions and rules.
#
# Maps to the GitHub Rulesets API resource. When fetched from the
# list endpoint, `rules` may be empty — fetch by ID to get full rules.
struct Ruleset
  include JSON::Serializable

  # GitHub-assigned ruleset ID. Nil for new rulesets.
  property id : Int64?
  # Display name shown in GitHub UI.
  property name : String
  # Enforcement level: "active", "evaluate", or "disabled".
  property enforcement : String
  # Target type: "branch" (default) or "tag".
  property target : String
  # Conditions that determine which branches/tags this ruleset applies to.
  property conditions : Hash(String, JSON::Any)?
  # Ordered list of rules to enforce.
  property rules : Array(Rule) = [] of Rule

  def initialize(
    @name : String,
    @enforcement : String = "active",
    @target : String = "branch",
    @conditions : Hash(String, JSON::Any)? = nil,
    @rules : Array(Rule) = [] of Rule,
  )
  end
end

# Configuration for a single branch type (e.g. default_branch, release).
#
# Deserialized from `.gitorules.yml`. Each field is optional — only
# specified rules are enforced.
struct BranchRuleConfig
  include YAML::Serializable

  def initialize
  end

  # Allow only merge commits. Value: "only".
  property merge : String?
  # Allow only squash merges. Value: "only".
  property squash : String?
  # Allow only rebase merges. Value: "only".
  property rebase : String?
  # Custom ruleset display name (overrides auto-generated).
  property name : String?
  # Branch name pattern for release branches (e.g. "v*").
  property pattern : String?
  # Required status check contexts (e.g. "check / check").
  property checks : Array(String)?
  # Require linear history (no merge commits).
  property linear_history : Bool?
  # Auto-delete head branches after merge.
  property delete_branch : Bool?

  # Validates configuration values and collects errors/warnings.
  #
  # Checks merge method fields for invalid values and warns about
  # unsupported fields. Raises on invalid config, prints warnings
  # to STDERR for unsupported features.
  #
  # @param type_name [String] Branch type name for error messages (e.g. "default_branch")
  # @raise [RuntimeError] If merge/squash/rebase has invalid value
  def validate!(type_name : String = "?") : Nil
    errors = [] of String
    warnings = [] of String

    {% for field in ["merge", "squash", "rebase"] %}
      unless (value = {{ field.id }}) == "only" || value.nil?
        errors << "rules.#{type_name}.#{ {{ field }} }: expected \"only\" or nil, got #{value.inspect}"
      end
    {% end %}

    collect_pending_warnings(warnings, type_name)
    warnings.each { |w| STDERR.puts "Warning: #{w}" }

    unless errors.empty?
      raise errors.join("\n")
    end
  end

  # Warns about configured-but-unenforced fields.
  private def collect_pending_warnings(warnings : Array(String), type_name : String) : Nil
    if linear_history == true
      warnings << "rules.#{type_name}.linear_history: field not yet implemented — ignoring"
    end

    if delete_branch == true
      warnings << "rules.#{type_name}.delete_branch: field not yet implemented — ignoring"
    end
  end

  # Returns true if any check contains glob characters (*, ?, [)
  @[YAML::Field(ignore: true)]
  def glob_checks? : Bool
    checks.try &.any? { |c| c.includes?('*') || c.includes?('?') || c.includes?('[') } || false
  end

  # Checks if actual check contexts match expected patterns (supports glob).
  # Each expected pattern must match at least one actual check.
  # Exact patterns use direct equality, glob patterns use File.match?.
  @[YAML::Field(ignore: true)]
  def checks_match?(actual : Array(String)) : Bool
    expected = checks
    return false unless expected
    return false if actual.empty?

    expected.all? do |pattern|
      if pattern.includes?('*') || pattern.includes?('?') || pattern.includes?('[')
        actual.any? { |c| File.match?(pattern, c) }
      else
        actual.includes?(pattern)
      end
    end
  end

  # Validates at most one merge method set to "only".
  #
  # Prints error to STDERR if multiple methods conflict.
  # Returns true if valid, false on conflict.
  @[YAML::Field(ignore: true)]
  def validate_merge_methods! : Bool
    conflicting = [] of String
    conflicting << "merge" if merge == "only"
    conflicting << "squash" if squash == "only"
    conflicting << "rebase" if rebase == "only"
    if conflicting.size > 1
      STDERR.puts "Error: only one merge method allowed per rule (found #{conflicting.map { |f| "#{f}: only" }.join(" + ")})"
      return false
    end
    true
  end

  # Resolves the effective merge method from config shorthand.
  #
  # Returns one of `"merge"`, `"squash"`, `"rebase"`, or `nil` if none set.
  @[YAML::Field(ignore: true)]
  def merge_method : String?
    return "squash" if squash == "only"
    return "rebase" if rebase == "only"
    return "merge" if merge == "only"
    nil
  end
end

# Configuration for a single workflow file sync entry.
#
# Maps a workflow target (e.g. "ci.yml") to a local template file.
# Optional `extra_steps` points at a local YAML file with additional
# steps appended at the anchor marker in the base template.
struct WorkflowConfig
  include YAML::Serializable

  def initialize
  end

  # Local template file path (e.g. "templates/ci.yml").
  property source : String?
  # Local file with extra steps appended at the anchor (optional).
  property extra_steps : String?
  # Custom anchor marker name (defaults to "gitorules:extra-steps").
  property extra_steps_anchor : String?
end

# Per-org configuration within a multi-org config.
#
# Each org can have its own repository list and rules.
struct OrgConfig
  include YAML::Serializable

  def initialize
  end

  # Explicit list of repository names (short names, e.g. ["docscribe"]).
  property repos : Array(String)?
  # Map of branch type names to their rule configuration.
  property rules : Hash(String, BranchRuleConfig)?
  # Map of workflow targets to their template sources.
  property workflows : Hash(String, WorkflowConfig)?
  # Map of file targets to their local sources (allowlisted paths only).
  property files : Hash(String, WorkflowConfig)?
end

# Repository settings managed by gitorules.
#
# Every field is optional: `nil` means "leave whatever GitHub has".
# That is what makes one block safe to apply across a whole fleet
# without touching keys nobody asked to manage.
struct RepoSettings
  include YAML::Serializable
  include JSON::Serializable

  def initialize
  end

  # Repository description. Empty string clears it.
  property description : String? = nil
  # Repository homepage URL. Empty string clears it.
  property homepage : String? = nil
  # Topic list. Replaces the full set, so it is only sent when set.
  property topics : Array(String)? = nil
  # Issues, wiki, projects and discussions switches.
  property has_issues : Bool? = nil
  property has_wiki : Bool? = nil
  property has_projects : Bool? = nil
  property has_discussions : Bool? = nil
  # Merge button and branch hygiene switches.
  property allow_merge_commit : Bool? = nil
  property allow_squash_merge : Bool? = nil
  property allow_rebase_merge : Bool? = nil
  property allow_auto_merge : Bool? = nil
  property delete_branch_on_merge : Bool? = nil
  property allow_update_branch : Bool? = nil

  # Boolean fields as `{API key, value}` pairs, in config order.
  def flag_pairs : Array({String, Bool?})
    [
      {"has_issues", has_issues},
      {"has_wiki", has_wiki},
      {"has_projects", has_projects},
      {"has_discussions", has_discussions},
      {"allow_merge_commit", allow_merge_commit},
      {"allow_squash_merge", allow_squash_merge},
      {"allow_rebase_merge", allow_rebase_merge},
      {"allow_auto_merge", allow_auto_merge},
      {"delete_branch_on_merge", delete_branch_on_merge},
      {"allow_update_branch", allow_update_branch},
    ]
  end

  # Body for `PATCH /repos/{repo}`.
  #
  # Topics are excluded: GitHub only accepts them through the
  # dedicated `/topics` endpoint.
  def patch_fields : Hash(String, JSON::Any)
    fields = {} of String => JSON::Any
    fields["description"] = JSON::Any.new(description) unless description.nil?
    fields["homepage"] = JSON::Any.new(homepage) unless homepage.nil?
    flag_pairs.each do |(key, value)|
      fields[key] = JSON::Any.new(value) unless value.nil?
    end
    fields
  end

  # True when at least one field is managed.
  def configured? : Bool
    !patch_fields.empty? || !topics.nil?
  end
end

# A single GitHub issue label.
#
# Maps to the GitHub Labels API resource. Only the fields managed
# by gitorules are modeled; extra API fields are ignored on parse
# and never sent on create/update.
struct Label
  include JSON::Serializable
  include YAML::Serializable

  # Label name (unique per repository).
  property name : String = ""
  # Hex color without leading `#` (e.g. `d73a4a`).
  property color : String = ""
  # Optional short description.
  property description : String? = nil

  def initialize(@name : String = "", @color : String = "", @description : String? = nil)
  end

  # Normalized color for comparison (strips `#`, lowercases).
  def norm_color : String
    color.lchop('#').downcase
  end

  # Normalized description for comparison (nil and blank are equal).
  def norm_description : String
    (description || "").strip
  end
end

# Named repository group with its own selectors and rules.
#
# `repos` holds explicit names or glob selectors (e.g. `unurgunite/*-api`).
# `exclude` removes repositories from the scope (exact or glob).
# `rules`, `labels` and `workflows` override `defaults` per field.
struct ScopeConfig
  include YAML::Serializable

  def initialize
  end

  # Repository selectors: exact `owner/name` entries or glob patterns.
  property repos : Array(String)?
  # Repositories to exclude from this scope (exact or glob).
  property exclude : Array(String)?
  # Map of branch type names to their rule configuration.
  property rules : Hash(String, BranchRuleConfig)?
  # Label configuration (reserved for future use).
  property labels : YAML::Any?
  # Workflow configuration (reserved for future use).
  property workflows : YAML::Any?
end

# Global fallback values merged under every scope.
struct DefaultsConfig
  include YAML::Serializable

  def initialize
  end

  # Fallback branch rules, overridden per scope.
  property rules : Hash(String, BranchRuleConfig)?
  # Fallback label configuration (reserved for future use).
  property labels : YAML::Any?
  # Fallback workflow configuration (reserved for future use).
  property workflows : YAML::Any?
end

# Top-level `.gitorules.yml` configuration.
struct Config
  include YAML::Serializable

  def initialize
  end

  # GitHub organization name (single-org mode).
  property org : String?
  # Explicit list of repository names (single-org mode).
  property repos : Array(String)?
  # Map of branch type names to their rule configuration (single-org mode).
  property rules : Hash(String, BranchRuleConfig)?
  # Map of workflow targets to template sources (single-org mode).
  property workflows : Hash(String, WorkflowConfig)?
  # Map of file targets to local sources (single-org mode, allowlisted paths only).
  property files : Hash(String, WorkflowConfig)?
  # Multi-org configuration (overrides single-org fields).
  property orgs : Hash(String, OrgConfig)?
  # Repository settings applied to every managed repository.
  property settings : RepoSettings?
  # Wanted issue labels applied to every managed repository.
  property labels : Array(Label)?
  # Orphan handling for labels: prune|warn|ignore (default warn).
  property labels_sync : String?
  # Global fallback values merged under every scope.
  property defaults : DefaultsConfig?
  # Named scopes (when present, replaces legacy org/orgs lookup).
  property scopes : Hash(String, ScopeConfig)?

  # Returns rules for a specific repo, considering multi-org config.
  #
  # With `scopes` configured, returns merged `defaults` + owning scope
  # rules. In single-org mode returns top-level rules.
  # In multi-org mode looks up which org owns the repo.
  #
  # @param repo [String] Full repository name (org/repo)
  # @return [Hash(String, BranchRuleConfig)?] Rules for the repo's org
  def rules_for(repo : String) : Hash(String, BranchRuleConfig)?
    if scopes
      return Gitorules::ScopeResolver.new(self).effective_rules(repo)
    end

    return rules if rules # single-org mode

    org_name = repo.split("/").first?
    if org_name && (config_orgs = orgs)
      org_config = config_orgs[org_name]?
      return org_config.rules if org_config
    end

    nil
  end

  # Returns workflows for a specific repo, considering multi-org config.
  #
  # Mirrors `#rules_for`: single-org mode returns top-level workflows,
  # multi-org mode looks up the owning org.
  #
  # @param repo [String] Full repository name (org/repo)
  # @return [Hash(String, WorkflowConfig)?] Workflows for the repo's org
  def workflows_for(repo : String) : Hash(String, WorkflowConfig)?
    return workflows if workflows # single-org mode

    org_name = repo.split("/").first?
    if org_name && (config_orgs = orgs)
      org_config = config_orgs[org_name]?
      return org_config.workflows if org_config
    end

    nil
  end

  # Returns files for a specific repo, considering multi-org config.
  #
  # Mirrors `#workflows_for`: single-org mode returns top-level files,
  # multi-org mode looks up the owning org. Keys are repository-relative
  # target paths validated against the file allowlist.
  #
  # @param repo [String] Full repository name (org/repo)
  # @return [Hash(String, WorkflowConfig)?] Files for the repo's org
  def files_for(repo : String) : Hash(String, WorkflowConfig)?
    return files if files # single-org mode

    org_name = repo.split("/").first?
    if org_name && (config_orgs = orgs)
      org_config = config_orgs[org_name]?
      return org_config.files if org_config
    end

    nil
  end

  # Returns all known type keys across all orgs (for column headers).
  def all_type_keys : Array(String)
    if scopes = self.scopes
      keys = [] of String
      if defaults = self.defaults
        keys.concat(defaults.rules.try(&.keys) || [] of String)
      end
      scopes.each_value do |scope|
        keys.concat(scope.rules.try(&.keys) || [] of String)
      end
      return keys.uniq
    end

    org_keys = orgs.try &.values.flat_map { |o| o.rules.try(&.keys) || [] of String } || [] of String
    (org_keys + (rules.try(&.keys) || [] of String)).uniq
  end
end

# CLI options passed via command-line flags.
#
# A class, not a struct: flags are filled in from `OptionParser` blocks,
# and a block parameter of a struct type is a copy, so every assignment
# inside the block would land on the copy and be lost.
class Options
  # Operation mode: "status", "apply", "diff", "init".
  # Empty string means no command was given — show help.
  property mode : String = ""
  # Target specific repository (full name).
  property repo : String? = nil
  # Preview changes without applying.
  property? dry_run : Bool = false
  # Show diff without making changes.
  property? diff : Bool = false
  # JSON output mode (machine-readable).
  property? json : Bool = false
  # Suppress all output except errors.
  property? quiet : Bool = false
  # Show unchanged workflows and detailed output.
  property? verbose : Bool = false
  # Skip confirmation prompt (apply mode).
  property? yes : Bool = false
  # GitHub personal access token.
  property token : String? = nil
  # GitHub App ID (for GitHub App auth).
  property app_id : String? = nil
  # GitHub App private key content (for GitHub App auth).
  property private_key : String? = nil
  # GitHub App installation ID (for GitHub App auth).
  property installation_id : String? = nil
  # GitHub organization name.
  property org : String? = nil
  # Restrict processing to a single named scope.
  property scope : String? = nil
  # Standard CI template for init (ruby, node, crystal, gradle).
  property template : String? = nil
  # Subsystem filter (comma-separated: branch,labels,workflows,files).
  property only : String? = nil
  # Repositories to exclude (owner/name, exact or glob).
  property exclude : Array(String) = [] of String
  # Config file path gathered during parsing (default: .gitorules.yml).
  property config_path : String = ".gitorules.yml"
  # Overwrite the config in place (migrate only).
  property? in_place : Bool = false

  def initialize
  end
end
