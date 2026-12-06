require "option_parser"

module Gitorules
  class CLI
    # Signals a controlled exit with a specific exit code.
    #
    # Used inside OptionParser blocks where `return` is forbidden,
    # to abort normal flow and return an exit code to the caller.
    #
    # Exit codes:
    #   0 - No changes needed (everything up-to-date)
    #   1 - Changes detected or applied
    #   2 - Error (config, auth, API failure)
    class ExitSignal < Exception
      getter code : Int32

      def initialize(@code : Int32)
      end
    end

    # Entry point for the CLI.
    #
    # Parses command-line arguments, loads config, and dispatches
    # to the appropriate engine command. Returns a shell exit code.
    #
    # @param args [Array(String)] Command-line arguments (default: ARGV)
    # @param input_io [IO] Input stream for prompts (default: STDIN)
    # @return [Int32] Exit code (0 = no changes, 1 = changes detected/applied, 2 = error)
    def self.run(args : Array(String) = ARGV, input_io : IO = STDIN) : Int32
      execute(args, input_io)
    rescue ex : ExitSignal
      ex.code
    end

    # Internal execution logic.
    #
    # Separated from `#run` so that ExitSignal raised in OptionParser
    # blocks can be caught without affecting the normal return path.
    #
    # @param args [Array(String)] Command-line arguments
    # @param input_io [IO] Input stream for prompts (default: STDIN)
    # @return [Int32] Exit code
    # @raise [ExitSignal] On --version, --help, or any error condition
    private def self.execute(args : Array(String), input_io : IO = STDIN)
      normalized = normalize_scope_verify(args)

      options, parser = build_options(normalized)

      if options.mode.empty?
        puts parser
        return 0
      end

      if code = offline_command(options)
        return code
      end

      run_with_options(options, options.config_path, input_io)
    end

    # Runs commands that need no token, so `lint`, `migrate` and `verify`
    # work without auth. Returns nil for network-backed commands.
    private def self.offline_command(options : Options) : Int32?
      case options.mode
      when "lint"
        Linter.lint_file(options.config_path)
      when "migrate"
        Migrator.migrate_file(options.config_path, options.in_place?, dry_run: options.dry_run?)
      when "verify"
        Verifier.verify_file(options.config_path, options.scope, options.json?)
      else
        if options.in_place?
          STDERR.puts "Warning: --in-place has no effect on '#{options.mode}' command"
        end
        nil
      end
    end

    # Declares every command and flag, then lets the *block* snapshot the
    # parser (help text) before parsing. Flag descriptions stay here; the
    # values land in the returned `Options`.
    #
    # @return [Options] Parsed options
    # @raise [ExitSignal] On --version, --help, or an invalid value
    private def self.build_options(args : Array(String)) : {Options, OptionParser}
      options = Options.new
      parser = OptionParser.new
      parser.banner = "Usage: gitorules <status|apply|diff|init|lint|migrate|verify> [options]\n\nCommands:\n"

      define_commands(parser, options)
      parser.separator "\nOptions:\n"
      define_selection_flags(parser, options)
      define_output_flags(parser, options)
      define_auth_flags(parser, options)
      define_meta_flags(parser, options)

      parser.parse(args)
      {options, parser}
    end

    # Subcommands. Each only records `options.mode`; dispatch happens later.
    private def self.define_commands(parser : OptionParser, options : Options) : Nil
      {
        "status"  => {"Show branch status for repositories", "status"},
        "apply"   => {"Apply branch configuration from .gitorules.yml", "apply"},
        "diff"    => {"Show pending changes without applying", "diff"},
        "init"    => {"Generate .gitorules.yml from existing branch rules", "init"},
        "lint"    => {"Validate config file schema and values", "lint"},
        "migrate" => {"Convert legacy config to defaults/scopes shape", "migrate"},
        "verify"  => {"Verify required checks are produced by workflows", "verify"},
      }.each do |name, (description, mode)|
        parser.on(name, description) { options.mode = mode }
      end
    end

    # What to process: repository, scope, subsystem and exclusion filters.
    private def self.define_selection_flags(parser : OptionParser, options : Options) : Nil
      parser.on("--dry-run", "Preview every write without performing it") do
        options.dry_run = true
      end
      parser.on("--diff", "Show pending changes (same as diff command)") do
        options.diff = true
      end
      define_target_flags(parser, options)
    end

    # Which repositories and subsystems a run touches.
    private def self.define_target_flags(parser : OptionParser, options : Options) : Nil
      parser.on("--repo REPO", "Target a single repository (owner/name)") { |v| options.repo = v }
      parser.on("--scope NAME", "Only process repositories in this scope") { |v| options.scope = v }
      parser.on("--only LIST", "Only process subsystems: branch,labels,workflows,files,settings (comma-separated)") do |v|
        options.only = v
      end
      parser.on("--exclude REPO", "Exclude repository (owner/name, repeatable)") do |v|
        options.exclude.concat(parse_exclude(v))
      end
      parser.on("--org ORG", "GitHub organization name (for init)") { |v| options.org = v }
      parser.on("--template NAME", "Standard CI template for init (ruby, node, crystal, gradle)") do |v|
        options.template = v
      end
    end

    # Splits a comma-separated --exclude value, dropping blanks so a
    # trailing comma does not add an empty pattern that matches nothing.
    private def self.parse_exclude(raw : String) : Array(String)
      raw.split(",").map(&.strip).reject(&.empty?)
    end

    # Output shape: JSON, quiet and verbose.
    private def self.define_output_flags(parser : OptionParser, options : Options) : Nil
      parser.on("--json", "Machine-readable JSON output") { options.json = true }
      parser.on("--quiet", "Suppress all output except errors") { options.quiet = true }
      parser.on("--verbose", "Show unchanged files and detailed output") { options.verbose = true }
      parser.on("--yes", "Skip confirmation prompt and apply immediately") { options.yes = true }
    end

    # PAT and GitHub App credentials.
    private def self.define_auth_flags(parser : OptionParser, options : Options) : Nil
      parser.on("--token TOKEN", "GitHub personal access token") { |v| options.token = v }
      parser.on("--app-id ID", "GitHub App ID (for GitHub App auth)") { |v| options.app_id = v }
      parser.on("--private-key PEM", "GitHub App private key (PEM content)") { |v| options.private_key = v }
      parser.on("--private-key-path PATH", "Path to GitHub App private key PEM file") do |v|
        options.private_key = File.read(v)
      rescue ex
        STDERR.puts "Error reading private key: #{ex.message}"
        raise ExitSignal.new(2)
      end
      parser.on("--installation-id ID", "GitHub App installation ID") { |v| options.installation_id = v }
    end

    # Config path, in-place rewrite, version and help.
    private def self.define_meta_flags(parser : OptionParser, options : Options) : Nil
      parser.on("--config PATH", "Path to config file (default: .gitorules.yml)") { |v| options.config_path = v }
      parser.on("--in-place", "Overwrite config file in place (migrate only)") do
        options.in_place = true
      end
      parser.on("--version", "Show version") do
        puts "gitorules v#{VERSION}"
        raise ExitSignal.new(0)
      end
      parser.on("-h", "--help", "Show help") do
        puts parser
        raise ExitSignal.new(0)
      end
    end

    private def self.run_with_options(options : Options, config_path : String, input_io : IO) : Int32
      client = build_client(options)

      # Handle init separately — no config needed
      if options.mode == "init"
        return handle_init(options, client)
      end

      loader = load_config(config_path, require_token!(client))
      validate_scope!(loader.config, options.scope)
      return 0 if skip_run?(options)

      engine = Engine.new(client, loader.config)

      repos, scope_groups = resolve_repos(loader, options)

      execute_command(engine, repos, options, STDOUT, input_io, scope_groups)
    end

    # The PAT every network-backed command needs.
    private def self.require_token!(client : GitHubClient) : String
      token = client.token
      return token if token

      STDERR.puts "Error: no auth token available"
      raise ExitSignal.new(2)
    end

    # True when `--only` selects no subsystem, in which case printing a
    # one-line reason is the whole run.
    private def self.skip_run?(options : Options) : Bool
      return false unless nothing_to_do?(parse_only_option!(options.only))

      STDOUT.puts "Skipped branch, labels, settings and workflows (--only #{options.only}). Nothing to do." unless options.quiet?
      true
    end

    # Loads and validates the config file, printing the same error text
    # for every failure path so exit code 2 always reads the same.
    private def self.load_config(config_path : String, token : String) : ConfigLoader
      loader = ConfigLoader.new(config_path, token)
      LabelsSync.validate!(loader.config)
      loader
    rescue ex : UnknownScopeError
      STDERR.puts "Error: #{ex.message}"
      raise ExitSignal.new(2)
    rescue ex
      STDERR.puts "Error loading config: #{ex.message}"
      raise ExitSignal.new(2)
    end

    # Rejects an unknown --scope before any work starts.
    private def self.validate_scope!(config : Config, scope_name : String?) : Nil
      return unless scope_name
      resolver = ScopeResolver.new(config)
      return if resolver.has_scope?(scope_name)

      STDERR.puts "Error: unknown scope '#{scope_name}'. Available scopes: #{resolver.scope_names.join(", ")}. Check the `scopes:` section in your config file or run without --scope to use all scopes."
      raise ExitSignal.new(2)
    end

    # True when an `--only` filter selects none of the known subsystems.
    #
    # Valid values are `branch`, `labels`, `workflows`, `files` and
    # `settings`. A validated set always contains at least one of them,
    # so this is only a safety net for empty or future values.
    private def self.nothing_to_do?(only_set : Set(String)?) : Bool
      return false unless only_set
      !only_set.includes?("branch") && !only_set.includes?("labels") &&
        !only_set.includes?("workflows") && !only_set.includes?("files") &&
        !only_set.includes?("settings")
    end

    private def self.build_client(options : Options) : GitHubClient
      app_id = options.app_id || ENV["GITHUB_APP_ID"]?
      private_key = options.private_key || ENV["GITHUB_APP_PRIVATE_KEY"]?
      installation_id = options.installation_id || ENV["GITHUB_APP_INSTALLATION_ID"]?

      if app_id && private_key && installation_id
        return GitHubClient.new(app_id, private_key, installation_id)
      end

      token = options.token || ENV["GITHUB_TOKEN"]?
      if token
        return GitHubClient.new(token)
      end

      STDERR.puts "Error: no auth method configured. Use --token / GITHUB_TOKEN for PAT, or --app-id + --private-key + --installation-id / GITHUB_APP_* env for GitHub App"
      STDERR.puts "Create a token: https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens"
      raise ExitSignal.new(2)
    end

    # Resolves target repositories, honoring --repo, --scope and --exclude.
    #
    # `--repo` wins as a debug override. With named scopes configured,
    # returns per-scope groups for grouped output plus a deduped flat list.
    private def self.resolve_repos(loader : ConfigLoader, options : Options) : Tuple(Array(String), Hash(String, Array(String))?)
      if repo = options.repo
        return {[repo], nil}
      end

      if loader.config.scopes
        groups = scope_groups(loader, options)
        flat = groups.values.flatten
        flat.uniq!
        return {flat, groups}
      end

      {filtered_repo_names(loader, options.exclude), nil}
    end

    # Explicit repo list from a single-org config, minus --exclude.
    private def self.filtered_repo_names(loader : ConfigLoader, exclude : Array(String)) : Array(String)
      repos = begin
        loader.repo_names
      rescue ex
        STDERR.puts "Error loading config: #{ex.message}"
        raise ExitSignal.new(2)
      end
      exclude.empty? ? repos : ScopeResolver.filter_exclude(repos, exclude)
    end

    # Expands named scopes into per-scope repo groups.
    private def self.scope_groups(loader : ConfigLoader, options : Options) : Hash(String, Array(String))
      loader.scope_groups(options.scope, options.exclude)
    rescue ex : UnknownScopeError
      STDERR.puts "Error: #{ex.message}"
      raise ExitSignal.new(2)
    rescue ex
      STDERR.puts "Error resolving scopes: #{ex.message}"
      raise ExitSignal.new(2)
    end

    # Parses `--only`, failing fast with exit code 2 on unknown values.
    private def self.parse_only_option!(raw : String?) : Set(String)?
      ScopeResolver.parse_only(raw)
    rescue ex : ArgumentError
      STDERR.puts "Error: #{ex.message}"
      raise ExitSignal.new(2)
    end

    # Normalizes `scope verify` to `verify`.
    #
    # Accepts both `gitorules verify` and `gitorules scope verify`
    # spellings; extra flags are preserved in order.
    private def self.normalize_scope_verify(args : Array(String)) : Array(String)
      if args.size >= 2 && args[0] == "scope" && args[1] == "verify"
        return ["verify"] + args[2..]
      end
      args
    end

    private def self.execute_command(engine : Engine, repos : Array(String), options : Options, io : IO, input_io : IO = STDIN, groups : Hash(String, Array(String))? = nil) : Int32
      warn_ignored_flags(options)

      case options.mode
      when "status"
        cmd_status(engine, repos, options, io)
      when "apply"
        cmd_apply(engine, repos, options, io, input_io)
      when "diff"
        cmd_diff(engine, repos, options, io, groups)
      else
        STDERR.puts "gitorules: unknown subcommand '#{options.mode}'"
        2
      end
    end

    # Warns when apply-only flags are passed to another command, so a
    # silently ignored --dry-run never reads as a preview.
    private def self.warn_ignored_flags(options : Options) : Nil
      return if options.mode == "apply"
      if options.dry_run? && !dry_run_aware?(options)
        STDERR.puts "Warning: --dry-run has no effect on '#{options.mode}' command"
      end
      STDERR.puts "Warning: --diff has no effect on '#{options.mode}' command" if options.diff?
    end

    # Commands whose writes honor --dry-run: `apply` is handled above,
    # `init --template` and `migrate --in-place` do their own checks.
    private def self.dry_run_aware?(options : Options) : Bool
      return true if options.mode == "migrate" && options.in_place?
      options.mode == "init" && !options.template.nil?
    end

    private def self.cmd_status(engine : Engine, repos : Array(String), options : Options, io : IO) : Int32
      if options.json?
        engine.status_json(repos, io, options.only)
      else
        engine.status(repos, quiet: options.quiet?, io: io, only: options.only)
      end
      0
    end

    private def self.cmd_apply(engine : Engine, repos : Array(String), options : Options, io : IO, input_io : IO) : Int32
      return 0 if apply_readonly(engine, repos, options, io)

      diff_io = IO::Memory.new
      engine.diff(repos, verbose: options.verbose?, io: diff_io, only: options.only)
      diff_text = diff_io.to_s
      io.print diff_text unless options.quiet?

      unless diff_has_changes?(diff_text)
        io.puts "no changes" unless options.quiet?
        return 0
      end

      return 1 unless options.dry_run? || confirmed?(diff_text, repos, options, input_io)

      engine.apply(repos, dry_run: options.dry_run?, quiet: options.quiet?, verbose: options.verbose?, io: io, only: options.only)
      1
    rescue ex : WorkflowError
      STDERR.puts "Error: #{ex.message}"
      2
    end

    # `apply --diff` and `apply --json` never write. Returns true when one
    # of them handled the run, so the interactive path below stays short.
    private def self.apply_readonly(engine : Engine, repos : Array(String), options : Options, io : IO) : Bool
      if options.diff?
        options.json? ? engine.diff_json(repos, io, options.only) : engine.diff(repos, verbose: options.verbose?, io: io, only: options.only)
        return true
      end
      return false unless options.json?

      engine.apply_json(repos, dry_run: options.dry_run?, io: io, only: options.only)
      true
    end

    # Asks before applying. `--yes` skips the prompt; anything but "y"
    # keeps the changes unimplemented and returns 1, not an error.
    private def self.confirmed?(diff_text : String, repos : Array(String), options : Options, input_io : IO) : Bool
      return true if options.yes?

      if deletion_planned?(diff_text)
        STDERR.puts "WARNING: prune deletions planned — review before applying."
      end
      STDERR.print confirm_prompt(count_changes(diff_text), repos.size, options.scope)
      answer = input_io.gets
      !!answer && answer.strip.downcase == "y"
    end

    # Builds the apply confirmation prompt with blast radius.
    #
    # Shows change and repo counts plus the scope name when available.
    # Falls back to the generic prompt when counts are unavailable.
    # Default answer stays No.
    #
    # @param change_count [Int32?] Number of changed lines, or nil
    # @param repo_count [Int32?] Number of repos, or nil
    # @param scope [String?] Scope name, or nil
    # @return [String] Prompt text ending with "[y/N] "
    def self.confirm_prompt(change_count : Int32?, repo_count : Int32?, scope : String?) : String
      if change_count && repo_count
        change_word = change_count == 1 ? "change" : "changes"
        repo_word = repo_count == 1 ? "repo" : "repos"
        if scoped = scope
          return "Apply #{change_count} #{change_word} to #{repo_count} #{repo_word} in scope #{scoped}? [y/N] "
        end
        return "Apply #{change_count} #{change_word} to #{repo_count} #{repo_word}? [y/N] "
      end
      "Apply these changes? [y/N] "
    end

    # Counts changed lines in diff output.
    #
    # @param diff_text [String] Rendered diff text
    # @return [Int32] Number of lines starting with +, - or ~
    def self.count_changes(diff_text : String) : Int32
      diff_text.lines.count do |line|
        stripped = line.strip
        stripped.starts_with?("+") || stripped.starts_with?("-") || stripped.starts_with?("~")
      end
    end

    # Returns true when the diff plans deletions.
    #
    # Matches prune delete lines such as "- Delete label".
    #
    # @param diff_text [String] Rendered diff text
    # @return [Bool] True when deletions are planned
    def self.deletion_planned?(diff_text : String) : Bool
      diff_text.lines.any? do |line|
        stripped = line.strip.downcase
        stripped.starts_with?("- delete") || stripped.starts_with?("- orphan") || stripped.includes?("prune")
      end
    end

    private def self.cmd_diff(engine : Engine, repos : Array(String), options : Options, io : IO, groups : Hash(String, Array(String))? = nil) : Int32
      if options.json?
        engine.diff_json(repos, io, options.only)
        return 0
      end

      if groups && options.repo.nil?
        return cmd_diff_scoped(engine, groups, options, io)
      end

      diff_io = IO::Memory.new
      engine.diff(repos, verbose: options.verbose?, io: diff_io, only: options.only)
      diff_text = diff_io.to_s
      io.print diff_text unless options.quiet?

      diff_has_changes?(diff_text) ? 1 : 0
    rescue ex : WorkflowError
      STDERR.puts "Error: #{ex.message}"
      2
    end

    # Scoped diff: grouped by scope with summary counters.
    #
    # Headers and counters always print (unless --quiet). Per-repo
    # details print only with --verbose to keep scoped output concise.
    private def self.cmd_diff_scoped(engine : Engine, groups : Hash(String, Array(String)), options : Options, io : IO) : Int32
      total_repos = groups.sum { |_, scope_repos| scope_repos.size }
      scopes_with_changes = groups.count { |scope_name, scope_repos| diff_one_scope(engine, scope_name, scope_repos, options, io) }

      print_diff_totals(io, options, total_repos, groups.size, scopes_with_changes)

      scopes_with_changes > 0 ? 1 : 0
    end

    private def self.diff_one_scope(engine : Engine, scope_name : String, scope_repos : Array(String), options : Options, io : IO) : Bool
      if scope_repos.empty?
        io.puts "Scope: #{scope_name} (0 repos)" unless options.quiet?
        return false
      end

      repo_word = scope_repos.size == 1 ? "repo" : "repos"
      io.puts "Scope: #{scope_name} (#{scope_repos.size} #{repo_word})" unless options.quiet?

      diff_io = IO::Memory.new
      engine.diff(scope_repos, io: diff_io, only: options.only)
      diff_text = diff_io.to_s
      has_changes = diff_has_changes?(diff_text)

      print_scope_result(io, options, diff_text, scope_repos.size, repo_word, has_changes)
      has_changes
    end

    private def self.print_scope_result(io : IO, options : Options, diff_text : String, repo_count : Int32, repo_word : String, has_changes : Bool)
      if options.verbose?
        io.print diff_text unless options.quiet?
        return
      end

      summary = diff_text.lines.last? || "Done: #{repo_count} repos processed"
      io.puts summary.strip unless options.quiet?
      return if options.quiet?

      if has_changes
        io.puts "  (#{repo_count} #{repo_word}, changes detected - use --verbose for details)"
      else
        io.puts "  (no changes)"
      end
    end

    private def self.print_diff_totals(io : IO, options : Options, total_repos : Int32, scope_count : Int32, scopes_with_changes : Int32)
      return if options.quiet?

      total_word = total_repos == 1 ? "repo" : "repos"
      scope_word = scope_count == 1 ? "scope" : "scopes"
      io.puts "Total: #{total_repos} #{total_word} in #{scope_count} #{scope_word}, #{scopes_with_changes} with changes"
    end

    private def self.diff_has_changes?(diff_text : String) : Bool
      diff_text.lines.any? do |line|
        stripped = line.strip
        stripped.starts_with?("+") || stripped.starts_with?("-") || stripped.starts_with?("~")
      end
    end

    private def self.handle_init(options : Options, client : GitHubClient) : Int32
      if template = options.template
        return handle_init_template(options, client, template)
      end

      repos = init_repos(options, client)

      if repos.empty?
        STDERR.puts "Error: no repositories found"
        raise ExitSignal.new(2)
      end

      generator = ConfigGenerator.new(client)
      generator.generate(repos)
      0
    end

    # Repositories to reverse-engineer for `init`, from --repo or --org.
    private def self.init_repos(options : Options, client : GitHubClient) : Array(String)
      if repo_name = options.repo
        return [repo_name]
      end

      unless org = options.org
        STDERR.puts "Error: --repo or --org required for init"
        raise ExitSignal.new(2)
      end

      begin
        client.list_repos(org).map { |name| "#{org}/#{name}" }
      rescue ex
        STDERR.puts "Error listing repositories for org '#{org}': #{ex.message}"
        raise ExitSignal.new(2)
      end
    end

    # Scaffolds a standard CI template into a fresh repository.
    #
    # Writes only allowlisted paths. Unknown templates and missing
    # --repo fail with exit code 2.
    private def self.handle_init_template(options : Options, client : GitHubClient, template : String) : Int32
      unless ConfigGenerator.template_files(template)
        STDERR.puts "Error: unknown template '#{template}'. Valid templates: #{ConfigGenerator.template_names.join(", ")}."
        raise ExitSignal.new(2)
      end

      repo = options.repo
      unless repo
        STDERR.puts "Error: --repo required for init --template"
        raise ExitSignal.new(2)
      end

      scaffold_template(client, template, repo, options.dry_run?)
      0
    end

    # Writes the template pack into *repo*, mapping both known errors and
    # unexpected ones to exit code 2 with a distinct message.
    private def self.scaffold_template(client : GitHubClient, template : String, repo : String, dry_run : Bool) : Nil
      generator = ConfigGenerator.new(client)
      generator.scaffold_template(template, repo, STDOUT, dry_run)
    rescue ex : FileSyncError | WorkflowError
      STDERR.puts "Error: #{ex.message}"
      raise ExitSignal.new(2)
    rescue ex
      STDERR.puts "Error scaffolding template '#{template}' in #{repo}: #{ex.message}"
      raise ExitSignal.new(2)
    end
  end
end
