import Foundation

/// Загрузки книг в фоновой `URLSession`: система качает сама, пока приложение
/// свёрнуто или выгружено, и будит его, когда файл готов (ADR-022).
///
/// Всё, что нужно знать о загрузке после перезапуска, лежит в самой задаче
/// (`taskDescription`), — отдельного списка на диске нет, рассинхронизироваться
/// нечему. Готовый файл сразу, ещё внутри колбэка сессии, проверяется и
/// переносится в папку входящих: оттуда его забирает импорт, даже если
/// приложение выгрузят раньше, чем он закончится.
public final class BackgroundDownloader: NSObject, @unchecked Sendable {
    /// Что качаем. Кодируется в описание задачи и переживает перезапуск.
    public struct Job: Codable, Hashable, Sendable {
        public let url: URL
        /// Каталог, чей пароль отдать серверу, если тот попросит.
        public let catalogID: UUID?
        public let title: String

        public init(url: URL, catalogID: UUID?, title: String) {
            self.url = url
            self.catalogID = catalogID
            self.title = title
        }

        var encoded: String? {
            (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
        }

        init?(encoded: String?) {
            guard let data = encoded?.data(using: .utf8),
                  let job = try? JSONDecoder().decode(Job.self, from: data) else { return nil }
            self = job
        }
    }

    public enum Event: Sendable {
        case progress(Job, Double)
        /// Файл проверен и лежит во входящих — осталось импортировать.
        case finished(Job, URL)
        /// Не получилось. `resumeData` есть — можно докачать с того же места.
        case failed(Job, String, resumeData: Data?)
        /// Сайт ответил проверкой «не робот» на этом адресе: пройти её в браузере
        /// и повторить.
        case browserCheck(Job, URL)
        case cancelled(Job)
    }

    public struct Running: Sendable {
        public let job: Job
        public let fraction: Double
    }

    public typealias CredentialsProvider = @Sendable (UUID) async -> OPDSClient.Credentials?

    public let identifier: String
    /// Папка входящих: сюда кладутся проверенные файлы до импорта.
    public let incoming: URL
    private let credentials: CredentialsProvider
    private var session: URLSession!

    private let lock = NSLock()
    private var handler: (@Sendable (Event) -> Void)?
    /// События, пришедшие раньше, чем их кто-то слушает (запуск в фоне).
    private var pending: [Event] = []
    /// Что задача оставила после `didFinishDownloadingTo`: файл или причину отказа.
    private var outcomes: [Int: Result<URL, OPDSError>] = [:]
    /// Последний сообщённый процент — не будим интерфейс на каждый пакет.
    private var reported: [Int: Int] = [:]

    public init(identifier: String, incoming: URL, credentials: @escaping CredentialsProvider) {
        self.identifier = identifier
        self.incoming = incoming
        self.credentials = credentials
        super.init()

        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.httpAdditionalHeaders = ["User-Agent": "MBook/0.1 (iOS; OPDS)"]
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "MBook.downloads"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// Подписка на события. Накопленное до подписки отдаётся сразу.
    public func setEventHandler(_ handler: @escaping @Sendable (Event) -> Void) {
        lock.lock()
        self.handler = handler
        let backlog = pending
        pending.removeAll()
        lock.unlock()
        backlog.forEach(handler)
    }

    public func start(_ job: Job, resumeData: Data? = nil) {
        let task: URLSessionDownloadTask
        if let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else {
            var request = URLRequest(url: job.url)
            // Пропуск после проверки «не робот» сайт принимает только с User-Agent
            // того браузера, в котором её прошли.
            if let agent = SiteCheck.userAgent(for: job.url.host()) {
                request.setValue(agent, forHTTPHeaderField: "User-Agent")
            }
            request.setValue("application/epub+zip, application/x-fictionbook+xml, application/zip, */*;q=0.5",
                             forHTTPHeaderField: "Accept")
            task = session.downloadTask(with: request)
        }
        task.taskDescription = job.encoded
        task.resume()
    }

    public func cancel(_ url: URL) {
        session.getAllTasks { tasks in
            for task in tasks where Job(encoded: task.taskDescription)?.url == url {
                task.cancel()
            }
        }
    }

    /// Загрузки, которые идут прямо сейчас, — в том числе начатые до перезапуска.
    public func running() async -> [Running] {
        await session.allTasks.compactMap { task in
            guard task.state == .running || task.state == .suspended,
                  let job = Job(encoded: task.taskDescription) else { return nil }
            let expected = task.countOfBytesExpectedToReceive
            let fraction = expected > 0 ? Double(task.countOfBytesReceived) / Double(expected) : 0
            return Running(job: job, fraction: fraction)
        }
    }

    private func emit(_ event: Event) {
        lock.lock()
        guard let handler else {
            pending.append(event)
            lock.unlock()
            return
        }
        lock.unlock()
        handler(event)
    }

    // MARK: - Правила

    /// Пароль отдаётся только хосту, у которого книгу и просили, и только по https,
    /// если начинали с https. Перенаправления в фоновой сессии система проходит
    /// сама, без спроса, — поэтому проверка здесь, а не на редиректе.
    static func mayAnswerChallenge(host: String, securely: Bool, original: URL?) -> Bool {
        guard let original, host.lowercased() == original.host?.lowercased() else { return false }
        if original.scheme?.lowercased() == "https", !securely { return false }
        return true
    }

    /// Итог ответа сервера до разбора файла. `body` — начало скачанного: по нему
    /// страница проверки «не робот» отличается от обычного отказа.
    static func check(response: URLResponse?, original: URL?, body: Data? = nil) -> OPDSError? {
        if let http = response as? HTTPURLResponse {
            if let body, let url = original ?? http.url,
               SiteCheck.isCheck(status: http.statusCode, html: String(decoding: body, as: UTF8.self),
                                 redirected: http.url != nil && http.url != original) {
                return .browserCheck(url)
            }
            switch http.statusCode {
            case 200..<300: break
            case 401, 403: return .unauthorized
            default: return .http(http.statusCode)
            }
        }
        if original?.scheme?.lowercased() == "https", response?.url?.scheme?.lowercased() == "http" {
            return .insecureRedirect
        }
        return nil
    }
}

// MARK: - Колбэки сессии

extension BackgroundDownloader: URLSessionDownloadDelegate {
    public func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0, let job = Job(encoded: downloadTask.taskDescription) else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let percent = Int(fraction * 100)
        lock.lock()
        let changed = reported[downloadTask.taskIdentifier] != percent
        reported[downloadTask.taskIdentifier] = percent
        lock.unlock()
        if changed { emit(.progress(job, fraction)) }
    }

    public func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        // Файл по `location` живёт только до выхода из этого метода.
        let outcome: Result<URL, OPDSError>
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        // Отказ — читаем начало ответа: не проверка ли это «не робот».
        let body = (200..<300).contains(status) ? nil : (try? FileHandle(forReadingFrom: location)).flatMap { handle in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 64 * 1024)
        }
        if let problem = Self.check(response: downloadTask.response, original: downloadTask.originalRequest?.url, body: body) {
            outcome = .failure(problem)
        } else {
            do {
                try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                let file = try BookFile.stage(
                    location, suggestedName: downloadTask.response?.suggestedFilename, into: incoming
                )
                outcome = .success(file)
            } catch let error as OPDSError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(.http(-1))
            }
        }
        lock.lock()
        outcomes[downloadTask.taskIdentifier] = outcome
        lock.unlock()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let outcome = outcomes.removeValue(forKey: task.taskIdentifier)
        reported[task.taskIdentifier] = nil
        lock.unlock()
        guard let job = Job(encoded: task.taskDescription) else { return }

        if let error {
            let nsError = error as NSError
            let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled, resumeData == nil {
                emit(.cancelled(job))
            } else if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorUserAuthenticationRequired
                        || nsError.code == NSURLErrorUserCancelledAuthentication {
                emit(.failed(job, OPDSError.unauthorized.localizedDescription, resumeData: nil))
            } else {
                emit(.failed(job, error.localizedDescription, resumeData: resumeData))
            }
            return
        }
        switch outcome {
        case .success(let file)?:
            emit(.finished(job, file))
        case .failure(.browserCheck(let url))?:
            emit(.browserCheck(job, url))
        case .failure(let problem)?:
            emit(.failed(job, problem.localizedDescription, resumeData: nil))
        case nil:
            emit(.failed(job, String(localized: "Загрузка оборвалась."), resumeData: nil))
        }
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic
                || space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // Как и на переднем плане: пароль нет, чужой хост или второй заход с тем же
        // паролем — отдаём серверу его 401, а не отменяем запрос.
        guard challenge.previousFailureCount == 0,
              Self.mayAnswerChallenge(host: space.host, securely: space.receivesCredentialSecurely,
                                      original: task.originalRequest?.url),
              let catalogID = Job(encoded: task.taskDescription)?.catalogID else {
            completionHandler(.rejectProtectionSpace, nil)
            return
        }
        let credentials = self.credentials
        Task {
            guard let found = await credentials(catalogID) else {
                completionHandler(.rejectProtectionSpace, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(user: found.user, password: found.password, persistence: .forSession))
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let identifier = self.identifier
        Task { @MainActor in BackgroundSessionEvents.complete(identifier) }
    }
}

/// Колбэк системы «события сессии доставлены»: его отдаёт делегат приложения,
/// а вызывает загрузчик, когда разберёт всё, с чем его разбудили.
@MainActor
public enum BackgroundSessionEvents {
    private static var handlers: [String: () -> Void] = [:]

    public static func store(_ handler: @escaping () -> Void, for identifier: String) {
        handlers[identifier] = handler
    }

    static func complete(_ identifier: String) {
        handlers.removeValue(forKey: identifier)?()
    }
}
