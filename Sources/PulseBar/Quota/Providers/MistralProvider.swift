import Foundation

/// Mistral：官方账单接口（beta），Vibe Code 和 API 各一份套餐额度，可能有 5 小时、每周、每月几个窗口。
/// 文档：https://docs.mistral.ai/api/endpoint/beta/billing 。`included` 文档还没写，取自官方开源的 mistral-vibe（`vibe/app_server/_billing.py`）。
struct MistralProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "mistral",
        name: "Mistral",
        brandID: "mistral",
        kind: .subscription,
        category: .modelAPI,
        summary: LocalizedMessage("provider.mistral.summary"),
        access: .apiKey(fieldLabel: .verbatim("Mistral API key"), placeholder: "",
                        helpURL: URL(string: "https://console.mistral.ai/api-keys")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "api.mistral.ai",
        keywords: ["Vibe", "Le Chat"]
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("Mistral")
        let result = try await HTTP.get(URL(string: "https://api.mistral.ai/v1/billing/budget")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        // key 有效，但没有席位，也没有查看用量的权限。
        if result.status == 403 { throw ProviderError.vendor(LocalizedMessage("provider.mistral.forbidden")) }
        var snapshot = try parse(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejected", ["provider": "Mistral"])), now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Response: Decodable {
        struct Window: Decodable {
            let name: String
            let usage_percentage: FlexNumber
            /// 下次请求才开始计时的窗口是 null。
            let resets_at: String?
        }
        struct Budget: Decodable {
            let usage_percentage: FlexNumber
            let reset_at: String?
            /// 套餐里有没有这份额度。旧版没有这一项，看 `initial_budget`；后者 2027-01-15 移除。
            let included: Bool?
            let initial_budget: FlexNumber?
            /// 旧版没有，只有上面按月的一份。
            let windows: [Window]?
        }
        let vibe_budget, api_budget: Budget?
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.quota", ["provider": "Mistral"]))
        var snapshot = ProviderSnapshot(fetchedAt: now)
        let budgets = [("vibe", "Vibe", response.vibe_budget), ("api", "API", response.api_budget)].compactMap { id, name, budget in
            budget.flatMap { $0.included ?? (($0.initial_budget?.value ?? 0) > 0) ? (id, name, $0) : nil }
        }
        for (id, name, budget) in budgets {
            let month = Response.Window(name: "month", usage_percentage: budget.usage_percentage, resets_at: budget.reset_at)
            for window in budget.windows.flatMap({ $0.isEmpty ? nil : $0 }) ?? [month] {
                let (period, duration): (String, TimeInterval?) = switch window.name {
                case "5h": ("fiveHour", 5 * 3600)
                case "week": ("weekly", 7 * 86400)
                case "month": ("monthly", nil)
                default: ("generic", nil) // 官方写明以后会有新的名字
                }
                // 只有一份额度时不写产品名，卡片上放不下。
                let names = (budgets.count > 1 ? [name] : []) + (period == "generic" ? [window.name] : [])
                snapshot.windows.append(QuotaWindow(
                    id: "\(id)-\(window.name)",
                    label: LocalizedMessage(names.isEmpty ? "window.\(period)" : "window.scoped.\(period)", ["name": names.joined(separator: " ")]),
                    usedPercent: window.usage_percentage.value, resetsAt: QuotaDates.iso(window.resets_at), duration: duration
                ))
            }
        }
        if snapshot.windows.isEmpty { throw ProviderError.vendor(LocalizedMessage("provider.mistral.noAllowance")) }
        return snapshot
    }
}
