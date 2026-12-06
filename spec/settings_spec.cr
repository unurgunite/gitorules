require "./spec_helper"

module Gitorules
  describe GitHubClient do
    token = "test-token"
    repo = "unurgunite/docscribe"
    client = GitHubClient.new(token)

    before_each do
      WebMock.reset
    end

    describe "#repo_settings" do
      it "parses the managed subset of the repository object" do
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}")
          .to_return(body: %({"description": "Docs tool", "homepage": "", "has_wiki": false, "delete_branch_on_merge": true, "stargazers_count": 12}))

        settings = client.repo_settings(repo)
        settings.description.should eq "Docs tool"
        settings.homepage.should eq ""
        settings.has_wiki.should be_false
        settings.delete_branch_on_merge.should be_true
        settings.has_issues.should be_nil
      end

      it "raises on 404" do
        WebMock.stub(:get, "https://api.github.com/repos/unurgunite/unknown")
          .to_return(status: 404)

        expect_raises(Exception, "Not found") do
          client.repo_settings("unurgunite/unknown")
        end
      end
    end

    describe "#repo_topics" do
      it "returns the topic names" do
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}/topics")
          .to_return(body: %({"names": ["cli", "crystal"]}))

        client.repo_topics(repo).should eq ["cli", "crystal"]
      end
    end

    describe "#update_repo_settings" do
      it "patches the declared fields" do
        stub = WebMock.stub(:patch, "https://api.github.com/repos/#{repo}")
          .to_return(body: %({"description": "Docs tool"}))

        fields = {"description" => JSON::Any.new("Docs tool")}
        client.update_repo_settings(repo, fields)
        stub.calls.should eq 1
      end

      it "sends nothing for an empty patch" do
        WebMock.reset
        client.update_repo_settings(repo, {} of String => JSON::Any)
      end
    end

    describe "#replace_topics" do
      it "puts the full topic list" do
        stub = WebMock.stub(:put, "https://api.github.com/repos/#{repo}/topics")
          .to_return(body: %({"names": ["cli"]}))

        client.replace_topics(repo, ["cli"])
        stub.calls.should eq 1
      end
    end
  end

  describe SettingsResource do
    client = GitHubClient.new("test-token")
    repo = "unurgunite/docscribe"
    yaml = <<-YAML
      org: unurgunite
      repos:
        - docscribe
      settings:
        description: Docs tool
        homepage: ""
        topics: [cli, crystal]
        has_wiki: false
        delete_branch_on_merge: true
      YAML

    settings_config = Config.from_yaml(yaml)

    before_each do
      WebMock.reset
    end

    it "treats matching values as unchanged" do
      resource = SettingsResource.new(client, settings_config)
      want = settings_config.settings.as(RepoSettings)
      have = RepoSettings.from_json(%({"description": "Docs tool", "homepage": "", "has_wiki": false, "delete_branch_on_merge": true}))
      entry = resource.build_entry(want, have, ["crystal", "cli"])
      entry.action.should eq "unchanged"
      entry.changes.should be_empty
    end

    it "reports every differing field, including topics" do
      resource = SettingsResource.new(client, settings_config)
      want = settings_config.settings.as(RepoSettings)
      have = RepoSettings.from_json(%({"description": "Old", "homepage": "https://old", "has_wiki": true, "delete_branch_on_merge": false}))
      entry = resource.build_entry(want, have, ["docs"])
      entry.action.should eq "update"
      entry.changes.join(" | ").should contain("description")
      entry.changes.join(" | ").should contain("homepage")
      entry.changes.join(" | ").should contain("has_wiki")
      entry.changes.join(" | ").should contain("delete_branch_on_merge")
      entry.changes.join(" | ").should contain("topics")
    end

    it "ignores fields the config does not declare" do
      resource = SettingsResource.new(client, settings_config)
      want = settings_config.settings.as(RepoSettings)
      have = RepoSettings.from_json(%({"description": "Docs tool", "has_projects": true}))
      entry = resource.build_entry(want, have, [] of String)
      entry.changes.join(" ").should_not contain("has_projects")
    end

    it "only fetches settings when configured" do
      bare = Config.from_yaml("org: unurgunite\nrepos:\n  - docscribe\nrules:\n  default_branch:\n    merge: only\n")
      resource = SettingsResource.new(client, bare)
      resource.configured?.should be_false
      resource.diff_entries(repo).should be_empty
    end

    describe "engine output" do
      it "prints pending changes on diff" do
        engine = Engine.new(client, settings_config)
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}")
          .to_return(body: %({"description": "Old", "has_wiki": true, "delete_branch_on_merge": false}))
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}/topics")
          .to_return(body: %({"names": []}))

        io = IO::Memory.new
        engine.diff([repo], io: io, only: "settings")
        output = io.to_s
        output.should contain("settings")
        output.should contain("Update settings")
      end

      it "performs zero writes on dry-run" do
        engine = Engine.new(client, settings_config)
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}")
          .to_return(body: %({"description": "Old", "has_wiki": true, "delete_branch_on_merge": false}))
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}/topics")
          .to_return(body: %({"names": []}))

        io = IO::Memory.new
        engine.apply([repo], dry_run: true, io: io, only: "settings")
        output = io.to_s
        output.should contain("Would update settings")
        output.should_not contain("Updated settings")
      end

      it "writes the patch and topics on apply" do
        engine = Engine.new(client, settings_config)
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}")
          .to_return(body: %({"description": "Old", "has_wiki": true, "delete_branch_on_merge": false}))
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}/topics")
          .to_return(body: %({"names": []}))
        patch = WebMock.stub(:patch, "https://api.github.com/repos/#{repo}")
          .to_return(body: "{}")
        topics = WebMock.stub(:put, "https://api.github.com/repos/#{repo}/topics")
          .to_return(body: %({"names": ["cli", "crystal"]}))

        io = IO::Memory.new
        engine.apply([repo], io: io, only: "settings")
        io.to_s.should contain("Updated settings")
        patch.calls.should eq 1
        topics.calls.should eq 1
      end

      it "emits one settings entry in JSON" do
        engine = Engine.new(client, settings_config)
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}")
          .to_return(body: %({"description": "Old"}))
        WebMock.stub(:get, "https://api.github.com/repos/#{repo}/topics")
          .to_return(body: %({"names": []}))

        io = IO::Memory.new
        engine.diff_json([repo], io, "settings")
        entries = JSON.parse(io.to_s).as_a[0]["changes"].as_a
        settings = entries.find { |e| e["resource"].as_s == "settings" }
        raise "no settings entry in #{entries}" unless settings
        settings["action"].as_s.should eq "update"
        settings["changes"].as_a.map(&.as_s).join(" ").should contain("description")
      end
    end
  end
end

module Gitorules
  describe Linter do
    it "accepts a settings block with false flags" do
      result = Linter.lint_content(<<-YAML, "settings.yml")
        org: unurgunite
        repos: [docscribe]
        settings:
          description: Docs tool
          topics: [cli, crystal]
          has_wiki: false
          delete_branch_on_merge: true
        YAML
      result.errors.should be_empty
    end

    it "rejects unknown settings keys instead of ignoring them" do
      result = Linter.lint_content(<<-YAML, "settings.yml")
        org: unurgunite
        repos: [docscribe]
        settings:
          has_wikiii: false
        YAML
      result.errors.join(" ").should contain("unknown settings field")
    end

    it "rejects a non-boolean flag" do
      result = Linter.lint_content(<<-YAML, "settings.yml")
        org: unurgunite
        repos: [docscribe]
        settings:
          has_wiki: "no"
        YAML
      result.errors.join(" ").should contain("must be true or false")
    end

    it "accepts a settings-only config" do
      result = Linter.lint_content(<<-YAML, "settings.yml")
        org: unurgunite
        repos: [docscribe]
        settings:
          has_wiki: false
        YAML
      result.errors.should be_empty
    end
  end
end
