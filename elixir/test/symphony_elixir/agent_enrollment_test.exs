defmodule SymphonyElixir.AgentEnrollmentTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentEnrollment
  alias SymphonyElixir.AgentProfiles.{Availability, Profile}
  alias SymphonyElixir.AgentRouter.Request

  @codex_key String.duplicate("a", 64)
  @claude_key String.duplicate("b", 64)
  @other_key String.duplicate("c", 64)

  @scope %{
    project: "sandbox-project",
    repositories: ["payments"],
    data_class: "synthetic",
    workspace_policy: "local-sandbox",
    access: :read
  }

  @slots %{{:codex, @codex_key} => %{running: 0, limit: 1}, {:claude, @claude_key} => %{running: 0, limit: 1}}

  setup do
    root = Path.join(System.tmp_dir!(), "agent-enrollment-#{System.unique_integer([:positive])}")
    registry_dir = Path.join(root, "registry")
    workspace = Path.join(root, "workspace")
    tools = Path.join(root, "tools")
    Enum.each([registry_dir, workspace, tools], &File.mkdir_p!/1)
    File.chmod!(registry_dir, 0o700)
    probe = Path.join(tools, "identity-probe")
    File.write!(probe, "#!/bin/sh\nexit 1\n")
    File.chmod!(probe, 0o755)
    on_exit(fn -> File.rm_rf!(root) end)

    path = Path.join(registry_dir, "enrollment.json")
    write_registry(path, document(probe))
    %{path: path, registry_dir: registry_dir, workspace: workspace, tools: tools, probe: probe}
  end

  test "loads a strict registry into profiles, bindings and a byte revision", %{path: path, probe: probe} do
    assert {:ok, enrollment} = AgentEnrollment.load(path)
    assert enrollment.probe == probe
    assert enrollment.bindings == %{codex: "codex-main", claude: "claude-main"}
    assert enrollment.revision == Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

    assert [
             %Profile{
               id: "codex-main",
               provider: :codex,
               account_key: @codex_key,
               scopes: [%{project: "sandbox-project", repositories: ["payments", "client"], access: :read}],
               options: [%{model: "codex-model", effort: nil, capabilities: [:research, :review]}]
             },
             %Profile{id: "claude-main", provider: :claude}
           ] = enrollment.profiles
  end

  test "routes with registry bindings after probing only bound providers", %{path: path, workspace: workspace, probe: probe} do
    assert {:ok, decision} = AgentEnrollment.route(path, workspace, request(), @slots, valid_probe())

    assert %{reason: :codex_preference, target: %{provider: :codex, profile_id: "codex-main", model: "codex-model"}} =
             decision

    assert Enum.map(decision.alternatives, & &1.provider) == [:claude, :codex]
    assert %{status: :selected, quota: :unknown} = find(decision, :codex)
    assert_received {:probed, :codex, ^probe, ^workspace}
    assert_received {:probed, :claude, ^probe, ^workspace}
    refute_received {:probed, :gemini, _, _}
  end

  test "rejects a request outside every enrolled scope", %{path: path, workspace: workspace} do
    for scope <- [
          %{@scope | project: "other-project"},
          %{@scope | repositories: ["payments", "private-repo"]},
          %{@scope | data_class: "customer"},
          %{@scope | workspace_policy: "shared-host"},
          %{@scope | access: :write}
        ] do
      assert {:blocked, decision} = AgentEnrollment.route(path, workspace, request(scope: scope), @slots, valid_probe())
      assert decision.reason == :no_eligible_candidates
      assert Enum.all?(decision.alternatives, &(&1.reason == :scope_denied))
    end
  end

  test "a changed identity between two phases blocks the next phase", %{path: path, workspace: workspace} do
    assert {:ok, %{target: %{provider: :codex}}} = AgentEnrollment.route(path, workspace, request(), @slots, valid_probe())

    switched = prober(%{codex: observation("codex", @other_key), claude: observation("claude", @other_key)})

    assert {:blocked, decision} = AgentEnrollment.route(path, workspace, request(), @slots, switched)
    assert decision.reason == :no_eligible_candidates
    assert decision.target == nil
    assert %{status: :rejected, reason: :identity_mismatch} = find(decision, :codex)
    assert %{status: :rejected, reason: :identity_mismatch} = find(decision, :claude)
  end

  test "quota stays unknown and missing or malformed slots wait", %{path: path, workspace: workspace} do
    for slots <- [
          %{},
          :not_a_map,
          %{{:codex, @codex_key} => %{running: -1, limit: 1}, {:claude, @claude_key} => %{running: "0", limit: 1}},
          %{{:codex, @other_key} => %{running: 0, limit: 4}, {:gemini, @claude_key} => %{running: 0, limit: 4}}
        ] do
      assert {:wait, decision} = AgentEnrollment.route(path, workspace, request(), slots, valid_probe())
      assert decision.reason == :waiting_for_capacity

      assert Enum.all?(
               decision.alternatives,
               &match?(%{status: :deferred, reason: :account_capacity_unknown, quota: :unknown}, &1)
             )
    end

    saturated = %{@slots | {:codex, @codex_key} => %{running: 1, limit: 1}}
    assert {:ok, decision} = AgentEnrollment.route(path, workspace, request(), saturated, valid_probe())
    assert %{status: :deferred, reason: :account_saturated} = find(decision, :codex)
    assert %{target: %{provider: :claude}} = decision
  end

  test "stale, mismatched, wrong-provider and malformed observations deny the profile", %{path: path, workspace: workspace} do
    claude = observation("claude", @claude_key)

    cases = [
      {observation("codex", @codex_key, age: 20_000), :identity_expired},
      {observation("codex", @codex_key, age: 5_000, ttl: 3_000), :identity_expired},
      {observation("codex", @other_key), :identity_mismatch},
      {observation("claude", @codex_key), :identity_denied},
      {observation("codex", @codex_key, ttl: 200_000), :identity_unverified},
      {observation("codex", @codex_key, age: -5_000), :identity_unverified},
      {observation("codex", "not-a-hash"), :identity_unverified},
      {Map.put(observation("codex", @codex_key), "email", "owner@example.com"), :identity_unverified},
      {%{observation("codex", @codex_key) | "version" => 2}, :identity_unverified},
      {{:error, :probe_failed}, :identity_unverified},
      {:raise, :identity_unverified},
      {:throw, :identity_unverified}
    ]

    for {codex, reason} <- cases do
      probe_fun = prober(%{codex: codex, claude: claude})

      assert {:ok, decision} = AgentEnrollment.route(path, workspace, request(), @slots, probe_fun)
      assert %{target: %{provider: :claude}} = decision
      assert %{status: :rejected, reason: ^reason} = find(decision, :codex)

      assert {:ok, _enrollment, %Availability{identities: identities}} =
               AgentEnrollment.observe(path, workspace, @slots, probe_fun)

      refute match?(%{status: :verified}, identities["codex-main"])
    end
  end

  test "registry files must be private, single-link, regular and bounded", context do
    %{path: path, registry_dir: registry_dir, probe: probe} = context
    contents = File.read!(path)

    File.chmod!(path, 0o644)
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)
    File.chmod!(path, 0o400)
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)
    File.chmod!(path, 0o600)

    File.chmod!(registry_dir, 0o755)
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)
    File.chmod!(registry_dir, 0o700)

    link = Path.join(registry_dir, "linked.json")
    File.ln_s!(path, link)
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(link)
    File.rm!(link)

    File.ln!(path, link)
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)
    File.rm!(link)
    assert {:ok, _enrollment} = AgentEnrollment.load(path)

    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(Path.relative_to(path, "/"))
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(Path.join(registry_dir, "missing.json"))
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(nil)

    write_registry(path, contents <> String.duplicate(" ", 1_048_576))
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)
    write_registry(path, "")
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)

    write_registry(path, document(probe))
    assert {:ok, _enrollment} = AgentEnrollment.load(path)
  end

  test "the probe must be a trusted regular executable outside the workspace", context do
    %{path: path, workspace: workspace, tools: tools, probe: probe} = context

    inside = Path.join(workspace, "identity-probe")
    File.write!(inside, "#!/bin/sh\nexit 1\n")
    File.chmod!(inside, 0o755)

    symlink = Path.join(tools, "linked-probe")
    File.ln_s!(probe, symlink)

    plain = Path.join(tools, "plain-probe")
    File.write!(plain, "#!/bin/sh\n")
    File.chmod!(plain, 0o644)

    shared = Path.join(tools, "shared-probe")
    File.write!(shared, "#!/bin/sh\n")
    File.chmod!(shared, 0o775)

    for untrusted <- [inside, symlink, plain, shared, Path.join(tools, "missing"), tools] do
      write_registry(path, document(untrusted))

      assert {:error, :agent_identity_unconfirmed} =
               AgentEnrollment.route(path, workspace, request(), @slots, valid_probe())
    end

    write_registry(path, document(probe))
    assert {:error, :agent_identity_unconfirmed} = AgentEnrollment.observe(path, tools, @slots, valid_probe())
    assert {:error, :agent_identity_unconfirmed} = AgentEnrollment.observe(path, Path.join(tools, "none"), @slots, valid_probe())
    assert {:error, :agent_identity_unconfirmed} = AgentEnrollment.observe(path, nil, @slots, valid_probe())
    refute_received {:probed, _, _, _}

    for relative <- ["identity-probe", "/tmp/../tmp/probe", "/tmp/probe/"] do
      write_registry(path, document(relative))
      assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)
    end
  end

  test "rejects invalid schemas, identifiers, bindings and limits", %{path: path, probe: probe} do
    base = document(probe)
    [codex, claude] = base["profiles"]

    invalid = [
      %{base | "version" => 2},
      %{base | "version" => 1.0},
      Map.put(base, "token", "secret"),
      Map.delete(base, "bindings"),
      %{base | "profiles" => [Map.put(codex, "oauth_token", "secret"), claude]},
      %{base | "profiles" => [codex, %{claude | "id" => "codex-main"}]},
      %{base | "profiles" => [codex, %{claude | "id" => "bad id"}]},
      %{base | "profiles" => [codex, %{claude | "account_key" => "owner@example.com"}]},
      %{base | "profiles" => [codex, %{claude | "account_key" => String.upcase(@claude_key)}]},
      %{base | "profiles" => []},
      %{base | "bindings" => %{}},
      %{base | "bindings" => %{"codex" => "missing"}},
      %{base | "bindings" => %{"codex" => "claude-main"}},
      %{base | "bindings" => %{"codex" => 1}},
      put_in_profile(base, ["scopes"], []),
      put_in_scope(base, "access", "admin"),
      put_in_scope(base, "repositories", []),
      put_in_scope(base, "repositories", ["payments", "payments"]),
      put_in_scope(base, "project", " padded "),
      put_in_scope(base, "extra", "value"),
      put_in_option(base, "capabilities", ["research", "deploy"]),
      put_in_option(base, "capabilities", []),
      put_in_option(base, "effort", ""),
      put_in_option(base, "model", 7),
      put_in_profile(base, ["options"], List.duplicate(hd(codex["options"]), 2)),
      put_in_profile(base, ["options"], [nil]),
      many_profiles(base, 33)
    ]

    for registry <- invalid do
      write_registry(path, registry)
      assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path), inspect(registry, limit: 8)
    end

    write_registry(path, String.replace_prefix(Jason.encode!(base), "{", ~s({"version":1,)))
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)

    write_registry(path, "{" <> String.duplicate("[", 10) <> "}")
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)

    write_registry(path, many_profiles(base, 32))
    assert {:ok, %{profiles: profiles}} = AgentEnrollment.load(path)
    assert length(profiles) == 32
  end

  test "reloads a changed registry for every phase", %{path: path, workspace: workspace, probe: probe} do
    assert {:ok, %{revision: first}} = AgentEnrollment.load(path)
    assert {:ok, %{target: %{provider: :codex}}} = AgentEnrollment.route(path, workspace, request(), @slots, valid_probe())

    write_registry(path, %{document(probe) | "bindings" => %{"claude" => "claude-main"}})
    assert {:ok, %{revision: second}} = AgentEnrollment.load(path)
    assert first != second

    assert {:ok, decision} = AgentEnrollment.route(path, workspace, request(), @slots, valid_probe())
    assert %{reason: :catalog_order, target: %{provider: :claude}} = decision
    assert Enum.map(decision.alternatives, & &1.provider) == [:claude]
    assert_received {:probed, :claude, _, _}

    write_registry(path, %{document(probe) | "version" => 3})
    assert {:error, :invalid_agent_enrollment} = AgentEnrollment.route(path, workspace, request(), @slots, valid_probe())
  end

  test "unknown provider, capability, access and key names never become atoms", %{path: path, probe: probe} do
    names = for label <- ~w(provider capability access binding key), do: "#{label}_#{System.unique_integer([:positive])}_unenrolled"
    [provider, capability, access, binding, key] = names
    base = document(probe)
    [codex, claude] = base["profiles"]

    for registry <- [
          %{base | "profiles" => [codex, %{claude | "provider" => provider}, %{claude | "id" => binding}]},
          put_in_option(base, "capabilities", [capability]),
          put_in_scope(base, "access", access),
          %{base | "bindings" => Map.put(base["bindings"], binding, "claude-main")},
          Map.put(base, key, true)
        ] do
      write_registry(path, registry)
      assert {:error, :invalid_agent_enrollment} = AgentEnrollment.load(path)
    end

    for name <- names do
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end

  test "the default probe executes a real isolated process and fails closed on missing output", %{path: path, probe: probe, workspace: workspace} do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: Path.dirname(workspace))
    codex = Jason.encode!(%{type: "profile_identity", result: observation("codex", @codex_key)})
    claude = Jason.encode!(%{type: "profile_identity", result: observation("claude", @claude_key)})
    File.write!(probe, "#!/bin/sh\ncase \"$1\" in codex) printf '%s\\n' '#{codex}';; claude) printf '%s\\n' '#{claude}';; esac\n")
    assert {:ok, _, %{identities: identities}} = AgentEnrollment.observe(path, workspace, @slots)
    assert identities["codex-main"].status == :verified
    assert {:ok, %{target: %{provider: :codex}}} = AgentEnrollment.route(path, workspace, request(), @slots)
    File.write!(probe, "#!/bin/sh\nexit 2\n")
    assert {:blocked, _} = AgentEnrollment.route(path, workspace, request(), @slots)
  end

  defp request(overrides \\ []) do
    struct!(
      %Request{
        run_id: "run-1",
        phase: :review,
        policy_version: "policy-1",
        requirements_revision: "requirements-1",
        workspace_id: "workspace-1",
        scope: @scope,
        profile_bindings: %{gemini: "smuggled-profile"},
        required_capabilities: [:review]
      },
      overrides
    )
  end

  defp document(probe) do
    %{
      "version" => 1,
      "probe" => probe,
      "bindings" => %{"codex" => "codex-main", "claude" => "claude-main"},
      "profiles" => [profile("codex-main", "codex", @codex_key), profile("claude-main", "claude", @claude_key)]
    }
  end

  defp profile(id, provider, account_key) do
    %{
      "id" => id,
      "provider" => provider,
      "account_key" => account_key,
      "scopes" => [
        %{
          "project" => "sandbox-project",
          "repositories" => ["payments", "client"],
          "data_class" => "synthetic",
          "workspace_policy" => "local-sandbox",
          "access" => "read"
        }
      ],
      "options" => [%{"model" => "#{provider}-model", "effort" => nil, "capabilities" => ["research", "review"]}]
    }
  end

  defp put_in_profile(document, keys, value) do
    update_in(document, ["profiles"], fn [first | rest] -> [put_in(first, keys, value) | rest] end)
  end

  defp put_in_scope(document, key, value) do
    update_in(document, ["profiles"], fn [first | rest] ->
      [%{first | "scopes" => [Map.put(hd(first["scopes"]), key, value)]} | rest]
    end)
  end

  defp put_in_option(document, key, value) do
    update_in(document, ["profiles"], fn [first | rest] ->
      [%{first | "options" => [Map.put(hd(first["options"]), key, value)]} | rest]
    end)
  end

  defp many_profiles(document, count) do
    profiles = for index <- 1..count, do: profile("codex-#{index}", "codex", @codex_key)
    %{document | "profiles" => profiles, "bindings" => %{"codex" => "codex-1"}}
  end

  defp write_registry(path, contents) when is_binary(contents) do
    File.write!(path, contents)
    File.chmod!(path, 0o600)
  end

  defp write_registry(path, document), do: write_registry(path, Jason.encode!(document))

  defp observation(provider, account_key, opts \\ []) do
    observed_at = System.system_time(:millisecond) - Keyword.get(opts, :age, 1_000)

    %{
      "version" => 1,
      "provider" => provider,
      "account_key" => account_key,
      "observed_at_ms" => observed_at,
      "expires_at_ms" => observed_at + Keyword.get(opts, :ttl, 60_000)
    }
  end

  defp valid_probe do
    prober(%{codex: observation("codex", @codex_key), claude: observation("claude", @claude_key)})
  end

  defp prober(results) do
    test = self()

    fn provider, probe, workspace ->
      send(test, {:probed, provider, probe, workspace})

      case Map.get(results, provider, {:error, :unavailable}) do
        :raise -> raise "probe crashed"
        :throw -> throw(:probe_failed)
        {:error, _reason} = error -> error
        observation -> {:ok, observation}
      end
    end
  end

  defp find(decision, provider), do: Enum.find(decision.alternatives, &(&1.provider == provider))
end
