import LodyCore
import UIKit

extension DataRuntime {
  func handle(_ id: String, _ request: RuntimeContract.HostRequest) {
    switch request {
    case .grant:
      grantWaiters.append(id)
      if let prefetchedGrant {
        self.prefetchedGrant = nil
        var grant = prefetchedGrant.value
        let elapsed = prefetchedGrant.requestedAt.duration(to: .now).components
        grant.expiresIn -= Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        if grant.expiresIn > 30, let workspace, WorkspaceModePins.shared.mode(workspace) == .plaintext {
          deliverGrant(grant)
          return
        }
      }
      if lan == nil { StreamsGrantKeychain.clear() }
      fetchGrant(allowCached: false)
    case .githubMentions(let params): githubMentions(id, params)
    case .shareRequest(let params): shareRequest(id, params)
    case .repoStorage(let params): repoStorage(id, params)
    }
  }
  private func repoStorage(_ id: String, _ params: RuntimeContract.RepoStorageParams) {
    typealias Call = RuntimeContract.HostCalls.RepoStorage
    guard let channel else { return }
    let scope = Self.repoStorageScope(params)
    guard let workspace, scope.workspaceId == workspace, scope.accountId == userId else {
      channel.fail(id: id, method: Call.method, code: "workspace_changed")
      return
    }
    RepoSqliteStore.queue.async { [weak self] in
      let outcome: Result<RuntimeContract.RepoStorageResult, RepoSqliteError>
      do {
        outcome = .success(try RepoSqliteStore.shared.execute(params))
      } catch let error as RepoSqliteError {
        DiagnosticsStore.shared.record("runtime", "repo_storage_error", fields: [
          "syncCode": error.code, "code": String(error.sqliteCode),
        ])
        outcome = .failure(error)
      } catch {
        DiagnosticsStore.shared.record("runtime", "repo_storage_error", fields: ["syncCode": "sqlite_error"])
        outcome = .failure(RepoSqliteError(code: "sqlite_error", sqliteCode: 1, retryable: false))
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.channel === channel else { return }
        switch outcome {
        case .success(let result):
          channel.reply(Call.self, id: id, result)
        case .failure(let error):
          channel.fail(id: id, method: Call.method, code: error.code, retryable: error.retryable)
        }
      }
    }
  }
  private static func repoStorageScope(_ params: RuntimeContract.RepoStorageParams) -> (accountId: String, workspaceId: String) {
    switch params {
    case .loadDoc(let p): return (p.accountId, p.workspaceId)
    case .saveDocSnapshot(let p): return (p.accountId, p.workspaceId)
    case .deleteDoc(let p): return (p.accountId, p.workspaceId)
    case .captureReplica(let p): return (p.accountId, p.workspaceId)
    case .compactFlock(let p): return (p.accountId, p.workspaceId)
    case .deleteFlockDoc(let p): return (p.accountId, p.workspaceId)
    case .writeCheckpoint(let p): return (p.accountId, p.workspaceId)
    case .saveMany(let p): return (p.accountId, p.workspaceId)
    case .docCursorIndexLoad(let p): return (p.accountId, p.workspaceId)
    case .docCursorIndexAdd(let p): return (p.accountId, p.workspaceId)
    case .docCursorIndexDelete(let p): return (p.accountId, p.workspaceId)
    case .loadCursor(let p): return (p.accountId, p.workspaceId)
    case .saveCursor(let p): return (p.accountId, p.workspaceId)
    case .deleteCursor(let p): return (p.accountId, p.workspaceId)
    case .loadRecovery(let p): return (p.accountId, p.workspaceId)
    case .saveRecovery(let p): return (p.accountId, p.workspaceId)
    case .deleteRecovery(let p): return (p.accountId, p.workspaceId)
    }
  }
  private func githubMentions(_ id: String, _ params: RuntimeContract.GitHubMentionsParams) {
    typealias Call = RuntimeContract.HostCalls.GithubMentions
    guard let channel, githubTasks[id] == nil else { return }
    guard let workspace, params.workspaceId == workspace, githubTasks.count < 4 else {
      channel.fail(id: id, method: Call.method, code: "github_mentions_unavailable"); return
    }
    githubTasks[id] = Task { [weak self] in
      var catalog: RuntimeContract.GitHubMentionsResult?
      if let result = try? await GitHubMentions.load(workspace: workspace, repo: params.repoFullName) {
        catalog = try? RuntimeJSON.decode(RuntimeContract.GitHubMentionsResult.self, from: result)
      }
      guard !Task.isCancelled, let self, self.channel === channel else { return }
      self.githubTasks.removeValue(forKey: id)
      if let catalog, self.workspace == workspace { channel.reply(Call.self, id: id, catalog) }
      else { channel.fail(id: id, method: Call.method, code: "github_mentions_unavailable") }
    }
  }
  private func shareRequest(_ id: String, _ params: RuntimeContract.ShareRequestParams) {
    typealias Call = RuntimeContract.HostCalls.ShareRequest
    guard let channel, shareTasks[id] == nil else { return }
    guard let workspace, let body = try? RuntimeJSON.object(params), body["workspaceId"] as? String == workspace,
          let operation = body["operation"] as? String, let args = body["args"] as? [String: Any],
          WorkspaceModePins.shared.mode(workspace) == .plaintext,
          shareTasks.count < 4 else {
      channel.fail(id: id, method: Call.method, code: "share_request_failed"); return
    }
    let user = userId
    shareTasks[id] = Task { [weak self] in
      var value: RuntimeContract.JSONValue?
      if let result = try? await SessionSharing.run(operation, args: args, workspace: workspace, userId: user) {
        value = try? RuntimeJSON.decode(RuntimeContract.JSONValue.self, from: result)
      }
      guard !Task.isCancelled, let self, self.channel === channel else { return }
      self.shareTasks.removeValue(forKey: id)
      if let value, self.workspace == workspace, self.userId == user { channel.reply(Call.self, id: id, .init(value: value)) }
      else { channel.fail(id: id, method: Call.method, code: "share_request_failed") }
    }
  }
  func fetchGrant(allowCached: Bool = false) {
    guard grantTask == nil else { return }
    guard let workspace, let view = webView else { deliverGrant(nil); return }
    if let lan {
      deliverGrant(.init(token: "lan-hub", gatewayBaseUrl: LanHubSchemeHandler.origin(lan), expiresIn: 365 * 86400, shardHostSuffix: nil))
      return
    }
    guard !LanInvite.isWorkspace(workspace), WorkspaceModePins.shared.mode(workspace) == .plaintext else { deliverGrant(nil); return }
    let user = userId
    do {
      guard let authToken = try AuthKeychain.read() else { throw NSError(domain: "MissingAuth", code: 1) }
      if allowCached,
         let cached = StreamsGrantKeychain.read(workspaceId: workspace, userId: user, authToken: authToken)
      {
        let grant = RuntimeContract.Grant(
          token: cached.token,
          gatewayBaseUrl: cached.gatewayBaseUrl,
          expiresIn: cached.expiresIn,
          shardHostSuffix: cached.shardHostSuffix
        )
        if self.grantWaiters.isEmpty {
          self.prefetchedGrant = (grant, .now)
        } else {
          self.deliverGrant(grant)
        }
        return
      }
      var request = URLRequest(url: URL(string: "\(BackendEnvironment.site)/api/loro-streams/token")!, timeoutInterval: 15)
      request.httpMethod = "POST"
      request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: ["workspaceId": workspace])
      let requestedAt = ContinuousClock.now
      grantTask = URLSession.shared.dataTask(with: request) { [weak self, weak view] data, response, error in
        DispatchQueue.main.async {
          guard let self, let view, self.webView === view else { return }
          self.grantTask = nil
          var grant: RuntimeContract.Grant?
          if WorkspaceModePins.shared.mode(workspace) == .plaintext, error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data,
             let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
             let token = value["token"] as? String, !token.isEmpty,
             let address = value["gatewayBaseUrl"] as? String,
             let url = URL(string: address), url.scheme == "https", url.user == nil, url.password == nil,
             let expiry = value["expiresIn"] as? Double, expiry > 0 {
            let nextGrant = RuntimeContract.Grant(
              token: token,
              gatewayBaseUrl: address,
              expiresIn: expiry,
              shardHostSuffix: value["shardHostSuffix"] as? String
            )
            grant = nextGrant
            if (try? AuthKeychain.read()) == authToken, self.userId == user, self.workspace == workspace {
              StreamsGrantKeychain.save(
                .init(token: token, gatewayBaseUrl: address, expiresIn: expiry, shardHostSuffix: nextGrant.shardHostSuffix),
                workspaceId: workspace, userId: user, authToken: authToken
              )
            }
          }
          if self.grantWaiters.isEmpty, let grant {
            self.prefetchedGrant = (grant, requestedAt)
          } else { self.deliverGrant(grant) }
        }
      }
      grantTask?.resume()
    } catch { deliverGrant(nil) }
  }
  private func deliverGrant(_ grant: RuntimeContract.Grant?) {
    guard let channel else { return }
    let waiters = grantWaiters
    grantWaiters.removeAll()
    for id in waiters {
      if let grant { channel.reply(RuntimeContract.HostCalls.Grant.self, id: id, grant) }
      else { channel.fail(id: id, method: RuntimeContract.HostCalls.Grant.method, code: "grant_failed", retryable: true) }
    }
  }
}
