require "json"

module Gitorules
  # Computed change for one repository's settings.
  #
  # Actions: `update`, `unchanged`.
  record SettingsChange, action : String, changes : Array(String)

  # Synchronizes GitHub repository settings.
  #
  # Compares only the fields declared in `settings:` and writes only
  # those, so one block can be applied to a fleet without touching
  # keys nobody asked to manage.
  class SettingsResource
    # Value used in JSON entries to identify this resource.
    RESOURCE = "settings"

    def initialize(@client : GitHubClient, @config : Config)
    end

    # Wanted settings from config, if any.
    def wanted : RepoSettings?
      @config.settings
    end

    # True when the config declares any repository settings.
    def configured? : Bool
      !!wanted.try(&.configured?)
    end

    # Computes pending changes without performing any writes.
    #
    # @param repo [String] Full repository name (owner/name)
    # @return [Array(SettingsChange)] Zero or one entry
    def diff_entries(repo : String) : Array(SettingsChange)
      want = wanted
      return [] of SettingsChange unless want
      have = @client.repo_settings(repo)
      have_topics = want.topics.nil? ? [] of String : @client.repo_topics(repo)
      [build_entry(want, have, have_topics)]
    end

    # Builds the entry from wanted vs actual values (pure, no I/O).
    #
    # @param want [RepoSettings] Desired values from config
    # @param have [RepoSettings] Current values from the API
    # @param have_topics [Array(String)] Current topics
    # @return [SettingsChange] Computed entry
    def build_entry(want : RepoSettings, have : RepoSettings, have_topics : Array(String)) : SettingsChange
      changes = text_changes(want, have)
      changes.concat(topic_changes(want.topics, have_topics))
      changes.concat(flag_changes(want, have))
      SettingsChange.new(action: changes.empty? ? "unchanged" : "update", changes: changes)
    end

    private def text_changes(want : RepoSettings, have : RepoSettings) : Array(String)
      changes = [] of String
      text_change(changes, "description", want.description, have.description)
      text_change(changes, "homepage", want.homepage, have.homepage)
      changes
    end

    private def text_change(changes : Array(String), key : String, want : String?, have : String?) : Nil
      return if want.nil?
      return if want.strip == have.to_s.strip
      changes << "#{key}: #{have.inspect} → #{want.inspect}"
    end

    private def topic_changes(want : Array(String)?, have : Array(String)) : Array(String)
      return [] of String if want.nil? || want.sort == have.sort
      ["topics: #{have.inspect} → #{want.inspect}"]
    end

    private def flag_changes(want : RepoSettings, have : RepoSettings) : Array(String)
      have_flags = have.flag_pairs.to_h
      want.flag_pairs.compact_map do |(name, value)|
        next if value.nil? || value == have_flags[name]?
        "#{name}: #{have_flags[name]?.inspect} → #{value.inspect}"
      end
    end

    # Prints human-readable settings status for a repository.
    #
    # @param repo [String] Full repository name (owner/name)
    # @param quiet [Bool] Suppress output
    # @param io [IO] Output stream
    # @param prefix [String] Progress prefix (e.g. `[1/2] `)
    def status(repo : String, quiet : Bool = false, io : IO = STDOUT, prefix : String = "")
      return unless configured?
      entry = diff_entries(repo).first
      return if quiet
      if entry.action == "unchanged"
        io.puts "#{prefix}#{repo}: settings up to date"
      else
        io.puts "#{prefix}#{repo}: settings: #{entry.changes.join(", ")}"
      end
    end

    # Prints pending settings changes without applying them.
    #
    # @param repo [String] Full repository name (owner/name)
    # @param quiet [Bool] Suppress output
    # @param io [IO] Output stream
    # @param prefix [String] Progress prefix (e.g. `[1/2] `)
    def diff(repo : String, quiet : Bool = false, io : IO = STDOUT, prefix : String = "")
      return unless configured?
      entry = diff_entries(repo).first
      return if quiet
      io.puts "#{prefix}=== #{repo} settings ==="
      if entry.action == "unchanged"
        io.puts "  settings up to date"
      else
        io.puts "  ~ Update settings: #{entry.changes.join(", ")}"
      end
    end

    # Applies settings changes. Dry-run performs zero writes.
    #
    # @param repo [String] Full repository name (owner/name)
    # @param dry_run [Bool] Preview only, perform no writes
    # @param quiet [Bool] Suppress output
    # @param io [IO] Output stream
    # @param prefix [String] Progress prefix (e.g. `[1/2] `)
    def apply(repo : String, dry_run : Bool = false, quiet : Bool = false, io : IO = STDOUT, prefix : String = "")
      want = wanted
      return unless want
      entry = diff_entries(repo).first
      return if entry.action == "unchanged"

      if dry_run
        io.puts "#{prefix}#{repo}: Would update settings (#{entry.changes.join(", ")})" unless quiet
        return
      end

      write(repo, want)
      io.puts "#{prefix}#{repo}: Updated settings (#{entry.changes.join(", ")})" unless quiet
    end

    private def write(repo : String, want : RepoSettings) : Nil
      fields = want.patch_fields
      @client.update_repo_settings(repo, fields) unless fields.empty?
      return unless topics = want.topics
      @client.replace_topics(repo, topics)
    end

    # Writes one settings entry in `{repo, resource, action, changes[]}`
    # shape, matching the label entries.
    #
    # @param json [JSON::Builder] Open builder (object or array context)
    # @param repo [String] Full repository name (owner/name)
    # @param entry [SettingsChange] Entry to serialize
    # @param dry_run [Bool] Include `dry_run: true` marker
    def write_json_entry(json : JSON::Builder, repo : String, entry : SettingsChange, dry_run : Bool = false)
      json.object do
        json.field "repo", repo
        json.field "resource", RESOURCE
        json.field "action", entry.action
        json.field "name", "repository"
        json.field "changes", entry.changes
        json.field "dry_run", true if dry_run
      end
    end
  end
end
