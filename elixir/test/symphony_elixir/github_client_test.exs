defmodule SymphonyElixir.GitHubClientTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.GitHub.Client

  test "decode_project_items_for_test normalizes project issues with project status" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "github",
      tracker_api_token: "token",
      tracker_owner: "zak1yan",
      tracker_repo: "games",
      tracker_project_number: 12
    )

    response = %{
      "data" => %{
        "user" => %{
          "projectV2" => %{
            "id" => "PVT_project",
            "fields" => %{
              "nodes" => [
                %{
                  "id" => "PVTSSF_status",
                  "name" => "Status",
                  "options" => [
                    %{"id" => "todo", "name" => "Todo"},
                    %{"id" => "done", "name" => "Done"}
                  ]
                }
              ]
            },
            "items" => %{
              "nodes" => [
                %{
                  "id" => "PVTI_1",
                  "fieldValues" => %{
                    "nodes" => [
                      %{
                        "field" => %{"id" => "PVTSSF_status", "name" => "Status"},
                        "name" => "Todo",
                        "optionId" => "todo"
                      }
                    ]
                  },
                  "content" => %{
                    "__typename" => "Issue",
                    "id" => "I_node_1",
                    "number" => 42,
                    "title" => "Test issue",
                    "body" => "Body text",
                    "url" => "https://github.com/zak1yan/games/issues/42",
                    "state" => "OPEN",
                    "labels" => %{"nodes" => [%{"name" => "Bug"}]},
                    "assignees" => %{"nodes" => [%{"id" => "U_1"}]},
                    "createdAt" => "2025-01-01T00:00:00Z",
                    "updatedAt" => "2025-01-02T00:00:00Z"
                  }
                }
              ],
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
            }
          }
        }
      }
    }

    assert {:ok, [issue], %{has_next_page: false, end_cursor: nil}} =
             Client.decode_project_items_for_test(response)

    assert issue.id == "42"
    assert issue.identifier == "42"
    assert issue.state == "Todo"
    assert issue.labels == ["bug"]
    assert issue.assignee_id == "U_1"
  end

  test "decode_project_items_for_test skips issues without status values" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "github",
      tracker_api_token: "token",
      tracker_owner: "zak1yan",
      tracker_repo: "games",
      tracker_project_number: 12
    )

    response = %{
      "data" => %{
        "user" => %{
          "projectV2" => %{
            "id" => "PVT_project",
            "fields" => %{
              "nodes" => [
                %{
                  "id" => "PVTSSF_status",
                  "name" => "Status",
                  "options" => [%{"id" => "todo", "name" => "Todo"}]
                }
              ]
            },
            "items" => %{
              "nodes" => [
                %{
                  "id" => "PVTI_1",
                  "fieldValues" => %{"nodes" => []},
                  "content" => %{
                    "__typename" => "Issue",
                    "id" => "I_node_1",
                    "number" => 42,
                    "title" => "Test issue",
                    "body" => "Body text",
                    "url" => "https://github.com/zak1yan/games/issues/42",
                    "state" => "OPEN",
                    "labels" => %{"nodes" => []},
                    "assignees" => %{"nodes" => []},
                    "createdAt" => "2025-01-01T00:00:00Z",
                    "updatedAt" => "2025-01-02T00:00:00Z"
                  }
                }
              ],
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
            }
          }
        }
      }
    }

    assert {:ok, [], %{has_next_page: false, end_cursor: nil}} =
             Client.decode_project_items_for_test(response)
  end

  test "decode_project_items_for_test returns an error when the status field is missing" do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "github",
      tracker_api_token: "token",
      tracker_owner: "zak1yan",
      tracker_repo: "games",
      tracker_project_number: 12
    )

    response = %{
      "data" => %{
        "user" => %{
          "projectV2" => %{
            "id" => "PVT_project",
            "fields" => %{"nodes" => []},
            "items" => %{
              "nodes" => [],
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
            }
          }
        }
      }
    }

    assert {:error, :missing_github_project_status_field} =
             Client.decode_project_items_for_test(response)
  end
end
