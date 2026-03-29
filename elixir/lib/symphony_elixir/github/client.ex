defmodule SymphonyElixir.GitHub.Client do
  @moduledoc """
  Thin GitHub API client for polling candidate issues from Projects v2.
  """

  require Logger

  alias SymphonyElixir.{Config, Issue}

  @project_items_page_size 50
  @max_error_body_log_bytes 1_000

  @user_project_items_query """
  query SymphonyGithubProjectItems(
    $owner: String!,
    $projectNumber: Int!,
    $first: Int!,
    $after: String
  ) {
    user(login: $owner) {
      projectV2(number: $projectNumber) {
        id
        fields(first: 50) {
          nodes {
            ... on ProjectV2SingleSelectField {
              id
              name
              options {
                id
                name
              }
            }
          }
        }
        items(first: $first, after: $after) {
          nodes {
            id
            fieldValues(first: 50) {
              nodes {
                ... on ProjectV2ItemFieldSingleSelectValue {
                  field {
                    ... on ProjectV2SingleSelectField {
                      id
                      name
                    }
                  }
                  name
                  optionId
                }
              }
            }
            content {
              __typename
              ... on Issue {
                id
                number
                title
                body
                url
                state
                labels(first: 20) {
                  nodes {
                    name
                  }
                }
                assignees(first: 1) {
                  nodes {
                    id
                  }
                }
                createdAt
                updatedAt
              }
            }
          }
          pageInfo {
            hasNextPage
            endCursor
          }
        }
      }
    }
  }
  """

  @org_project_items_query """
  query SymphonyGithubProjectItems(
    $owner: String!,
    $projectNumber: Int!,
    $first: Int!,
    $after: String
  ) {
    organization(login: $owner) {
      projectV2(number: $projectNumber) {
        id
        fields(first: 50) {
          nodes {
            ... on ProjectV2SingleSelectField {
              id
              name
              options {
                id
                name
              }
            }
          }
        }
        items(first: $first, after: $after) {
          nodes {
            id
            fieldValues(first: 50) {
              nodes {
                ... on ProjectV2ItemFieldSingleSelectValue {
                  field {
                    ... on ProjectV2SingleSelectField {
                      id
                      name
                    }
                  }
                  name
                  optionId
                }
              }
            }
            content {
              __typename
              ... on Issue {
                id
                number
                title
                body
                url
                state
                labels(first: 20) {
                  nodes {
                    name
                  }
                }
                assignees(first: 1) {
                  nodes {
                    id
                  }
                }
                createdAt
                updatedAt
              }
            }
          }
          pageInfo {
            hasNextPage
            endCursor
          }
        }
      }
    }
  }
  """

  @update_project_status_mutation """
  mutation SymphonyGithubUpdateProjectStatus(
    $projectId: ID!,
    $itemId: ID!,
    $fieldId: ID!,
    $optionId: String!
  ) {
    updateProjectV2ItemFieldValue(
      input: {
        projectId: $projectId,
        itemId: $itemId,
        fieldId: $fieldId,
        value: {singleSelectOptionId: $optionId}
      }
    ) {
      projectV2Item {
        id
      }
    }
  }
  """

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    with :ok <- validate_github_tracker_config(),
         {:ok, issues} <- fetch_project_issues() do
      {:ok, Enum.filter(issues, &active_issue?/1)}
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    normalized_states = state_names |> Enum.map(&normalize_state/1) |> MapSet.new()

    with :ok <- validate_github_tracker_config(),
         {:ok, issues} <- fetch_project_issues() do
      {:ok,
       Enum.filter(issues, fn %Issue{state: state} ->
         MapSet.member?(normalized_states, normalize_state(state))
       end)}
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    ids =
      issue_ids
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    case ids do
      [] ->
        {:ok, []}

      _ ->
        with :ok <- validate_github_tracker_config(),
             {:ok, issues} <- fetch_project_issues(ids) do
          wanted_ids = MapSet.new(ids)
          {:ok, Enum.filter(issues, fn %Issue{id: id} -> MapSet.member?(wanted_ids, id) end)}
        end
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    with :ok <- validate_github_tracker_config(),
         {:ok, issue_number} <- parse_issue_number(issue_id),
         {:ok, headers} <- rest_headers(),
         {:ok, %{status: status}} when status in [200, 201] <-
           Req.post(rest_issue_comments_url(issue_number),
             headers: headers,
             json: %{body: body},
             connect_options: [timeout: 30_000]
           ) do
      :ok
    else
      {:ok, response} -> {:error, {:github_api_status, response.status}}
      {:error, reason} -> {:error, {:github_api_request, reason}}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name)
      when is_binary(issue_id) and is_binary(state_name) do
    with :ok <- validate_github_tracker_config(),
         {:ok, state_metadata, item_id, project_id} <- resolve_state_update_target(issue_id, state_name),
         {:ok, response} <-
           graphql(@update_project_status_mutation, %{
             projectId: project_id,
             itemId: item_id,
             fieldId: state_metadata.field_id,
             optionId: state_metadata.option_id
           }),
         true <- get_in(response, ["data", "updateProjectV2ItemFieldValue", "projectV2Item", "id"]) == item_id,
         :ok <- maybe_close_issue_for_terminal_state(issue_id, state_name) do
      :ok
    else
      false -> {:error, :project_status_update_failed}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:github_unknown_payload, other}}
    end
  end

  @doc false
  @spec decode_project_items_for_test(map(), nil | [String.t()]) ::
          {:ok, [Issue.t()], map()} | {:error, term()}
  def decode_project_items_for_test(response, filter_ids \\ nil) do
    decode_project_items(response, filter_ids)
  end

  defp validate_github_tracker_config do
    tracker = Config.settings!().tracker

    cond do
      not is_binary(tracker.api_key) ->
        {:error, :missing_github_api_token}

      not is_binary(tracker.owner) ->
        {:error, :missing_github_owner}

      not is_binary(tracker.repo) ->
        {:error, :missing_github_repo}

      not is_integer(tracker.project_number) ->
        {:error, :missing_github_project_number}

      true ->
        :ok
    end
  end

  defp fetch_project_issues(filter_ids \\ nil) do
    do_fetch_project_issues(nil, [], filter_ids)
  end

  defp do_fetch_project_issues(after_cursor, acc_issues, filter_ids) do
    with {:ok, body} <- graphql(project_items_query(), project_query_variables(after_cursor)),
         {:ok, issues, page_info} <- decode_project_items(body, filter_ids) do
      updated_acc = acc_issues ++ issues

      case next_page_cursor(page_info) do
        {:ok, next_cursor} -> do_fetch_project_issues(next_cursor, updated_acc, filter_ids)
        :done -> {:ok, updated_acc}
      end
    end
  end

  defp project_query_variables(after_cursor) do
    tracker = Config.settings!().tracker

    %{
      owner: tracker.owner,
      projectNumber: tracker.project_number,
      first: @project_items_page_size,
      after: after_cursor
    }
  end

  defp resolve_state_update_target(issue_id, state_name) do
    with {:ok, [%{project_id: project_id, item_id: item_id, status_field: status_field} | _]} <-
           fetch_project_issue_metadata([issue_id]),
         {:ok, option_id} <- status_option_id(status_field, state_name) do
      {:ok, %{field_id: status_field.id, option_id: option_id}, item_id, project_id}
    else
      {:ok, []} -> {:error, :project_item_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_project_issue_metadata(issue_ids) do
    with {:ok, body} <- graphql(project_items_query(), project_query_variables(nil)),
         {:ok, _issues, _page_info, metadata} <- decode_project_items_with_metadata(body, issue_ids) do
      {:ok, metadata}
    end
  end

  defp maybe_close_issue_for_terminal_state(issue_id, state_name) do
    if done_state?(state_name) do
      close_issue(issue_id)
    else
      :ok
    end
  end

  defp close_issue(issue_id) do
    with {:ok, issue_number} <- parse_issue_number(issue_id),
         {:ok, headers} <- rest_headers(),
         {:ok, %{status: status}} when status in [200, 201] <-
           Req.patch(rest_issue_url(issue_number),
             headers: headers,
             json: %{state: "closed"},
             connect_options: [timeout: 30_000]
           ) do
      :ok
    else
      {:ok, response} -> {:error, {:github_api_status, response.status}}
      {:error, reason} -> {:error, {:github_api_request, reason}}
    end
  end

  defp graphql(query, variables) do
    payload = %{query: query, variables: variables}

    with {:ok, headers} <- graphql_headers(),
         {:ok, %{status: 200, body: body}} <-
           Req.post("https://api.github.com/graphql",
             headers: headers,
             json: payload,
             connect_options: [timeout: 30_000]
           ) do
      case body do
        %{"errors" => errors} -> {:error, {:github_graphql_errors, errors}}
        %{} -> {:ok, body}
        _ -> {:error, :github_unknown_payload}
      end
    else
      {:ok, response} ->
        Logger.error("GitHub GraphQL request failed status=#{response.status}#{error_context(response.body)}")
        {:error, {:github_api_status, response.status}}

      {:error, reason} ->
        Logger.error("GitHub GraphQL request failed: #{inspect(reason)}")
        {:error, {:github_api_request, reason}}
    end
  end

  defp graphql_headers do
    case Config.settings!().tracker.api_key do
      nil ->
        {:error, :missing_github_api_token}

      token ->
        {:ok,
         [
           {"Authorization", "Bearer " <> token},
           {"Content-Type", "application/json"},
           {"Accept", "application/vnd.github+json"}
         ]}
    end
  end

  defp rest_headers do
    graphql_headers()
  end

  defp decode_project_items(response, filter_ids) do
    with {:ok, issues, page_info, _metadata} <- decode_project_items_with_metadata(response, filter_ids) do
      {:ok, issues, page_info}
    end
  end

  defp decode_project_items_with_metadata(%{"data" => data}, filter_ids) when is_map(data) do
    case project_root_payload(data) do
      %{
        "projectV2" => %{
          "id" => project_id,
          "fields" => %{"nodes" => field_nodes},
          "items" => %{
            "nodes" => items,
            "pageInfo" => %{"hasNextPage" => has_next_page, "endCursor" => end_cursor}
          }
        }
      } ->
        tracker = Config.settings!().tracker

        case status_field(field_nodes, tracker.project_status_field) do
          {:ok, status_field} ->
            {:ok, issues, metadata} =
              collect_project_issues(items, project_id, status_field, filter_ids)

            {:ok, issues, %{has_next_page: has_next_page == true, end_cursor: end_cursor}, metadata}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :github_unknown_payload}
    end
  end

  defp decode_project_items_with_metadata(%{"errors" => errors}, _filter_ids) do
    {:error, {:github_graphql_errors, errors}}
  end

  defp decode_project_items_with_metadata(_response, _filter_ids) do
    {:error, :github_unknown_payload}
  end

  defp project_items_query do
    case Config.settings!().tracker.project_scope do
      "user" -> @user_project_items_query
      _ -> @org_project_items_query
    end
  end

  defp project_root_payload(%{"user" => payload}) when is_map(payload), do: payload
  defp project_root_payload(%{"organization" => payload}) when is_map(payload), do: payload
  defp project_root_payload(_data), do: nil

  defp collect_project_issues(items, project_id, status_field, filter_ids) do
    wanted_ids = filter_ids && MapSet.new(filter_ids)

    {issues, metadata} =
      Enum.reduce(items, {[], []}, fn item, {issues_acc, metadata_acc} ->
        append_normalized_issue(item, project_id, status_field, wanted_ids, issues_acc, metadata_acc)
      end)

    {:ok, Enum.reverse(issues), Enum.reverse(metadata)}
  end

  defp append_normalized_issue(item, project_id, status_field, wanted_ids, issues_acc, metadata_acc) do
    case normalize_project_issue(item, project_id, status_field, wanted_ids) do
      nil ->
        {issues_acc, metadata_acc}

      {issue, metadata} ->
        {[issue | issues_acc], [metadata | metadata_acc]}
    end
  end

  defp normalize_project_issue(item, project_id, status_field, wanted_ids) do
    with %{"content" => %{"__typename" => "Issue"} = content} <- item,
         issue_id = issue_id(content["number"]),
         true <- wanted_issue?(issue_id, wanted_ids),
         {:ok, state_name} <- issue_project_state(item, status_field) do
      issue =
        %Issue{
          id: issue_id,
          identifier: issue_identifier(content["number"]),
          title: content["title"],
          description: content["body"],
          priority: nil,
          state: state_name,
          branch_name: nil,
          url: content["url"],
          assignee_id: get_in(content, ["assignees", "nodes", Access.at(0), "id"]),
          labels: content |> get_in(["labels", "nodes"]) |> normalize_labels(),
          created_at: parse_datetime(content["createdAt"]),
          updated_at: parse_datetime(content["updatedAt"])
        }

      metadata = %{
        issue_id: issue.id,
        item_id: item["id"],
        project_id: project_id,
        status_field: status_field
      }

      {issue, metadata}
    else
      false ->
        nil

      nil ->
        nil

      {:error, :missing_project_status} ->
        Logger.warning("Skipping GitHub Project item without status value item_id=#{inspect(item["id"])}")
        nil
    end
  end

  defp issue_project_state(item, %{id: field_id}) do
    status_value =
      item
      |> get_in(["fieldValues", "nodes"])
      |> Enum.find(fn
        %{"field" => %{"id" => ^field_id}} -> true
        _ -> false
      end)

    case status_value do
      %{"name" => state_name} when is_binary(state_name) and state_name != "" -> {:ok, state_name}
      _ -> {:error, :missing_project_status}
    end
  end

  defp status_field(field_nodes, field_name) do
    case Enum.find(field_nodes, fn
           %{"name" => ^field_name, "options" => options} when is_list(options) -> true
           _ -> false
         end) do
      %{"id" => id, "name" => name, "options" => options} ->
        {:ok, %{id: id, name: name, options: options}}

      _ ->
        {:error, :missing_github_project_status_field}
    end
  end

  defp status_option_id(%{options: options}, state_name) do
    normalized_target = normalize_state(state_name)

    case Enum.find(options, fn
           %{"id" => option_id, "name" => name}
           when is_binary(option_id) and is_binary(name) ->
             normalize_state(name) == normalized_target

           _ ->
             false
         end) do
      %{"id" => option_id} -> {:ok, option_id}
      _ -> {:error, :project_status_option_not_found}
    end
  end

  defp next_page_cursor(%{has_next_page: true, end_cursor: end_cursor})
       when is_binary(end_cursor) and byte_size(end_cursor) > 0 do
    {:ok, end_cursor}
  end

  defp next_page_cursor(%{has_next_page: true}), do: {:error, :github_missing_end_cursor}
  defp next_page_cursor(_), do: :done

  defp active_issue?(%Issue{state: state}) do
    active_states = Config.settings!().tracker.active_states
    normalized_state = normalize_state(state)
    Enum.any?(active_states, &(normalize_state(&1) == normalized_state))
  end

  defp done_state?(state_name) do
    normalize_state(state_name) == "done"
  end

  defp wanted_issue?(_issue_id, nil), do: true
  defp wanted_issue?(issue_id, wanted_ids), do: MapSet.member?(wanted_ids, issue_id)

  defp issue_id(number) when is_integer(number), do: Integer.to_string(number)
  defp issue_id(number), do: to_string(number)

  defp issue_identifier(number) when is_integer(number), do: Integer.to_string(number)
  defp issue_identifier(number), do: to_string(number)

  defp normalize_labels(nodes) when is_list(nodes) do
    nodes
    |> Enum.map(fn %{"name" => name} -> name end)
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.downcase/1)
  end

  defp normalize_labels(_nodes), do: []

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_datetime(_value), do: nil

  defp parse_issue_number(issue_id) when is_binary(issue_id) do
    case Integer.parse(issue_id) do
      {number, ""} -> {:ok, number}
      _ -> {:error, :invalid_github_issue_number}
    end
  end

  defp normalize_state(state) when is_binary(state) do
    state
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_state(_state), do: ""

  defp rest_issue_url(issue_number) do
    tracker = Config.settings!().tracker
    "https://api.github.com/repos/#{tracker.owner}/#{tracker.repo}/issues/#{issue_number}"
  end

  defp rest_issue_comments_url(issue_number), do: rest_issue_url(issue_number) <> "/comments"

  defp error_context(body) do
    " body=" <> summarize_error_body(body)
  end

  defp summarize_error_body(body) when is_binary(body) do
    body
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate_error_body()
    |> inspect()
  end

  defp summarize_error_body(body) do
    body
    |> inspect(limit: 20, printable_limit: @max_error_body_log_bytes)
    |> truncate_error_body()
  end

  defp truncate_error_body(body) when is_binary(body) do
    if byte_size(body) > @max_error_body_log_bytes do
      binary_part(body, 0, @max_error_body_log_bytes) <> "...<truncated>"
    else
      body
    end
  end
end
