import Foundation
import Testing
@testable import PRMonitorCore

@Suite struct GitHubBackoffPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let transient = APIError.github(GitHubAPIError(statusCode: 502, kind: .transient))

    @Test func transientFailuresProgressExponentiallyAndStayCapped() throws {
        var policy = GitHubBackoffPolicy()
        var time = now
        let delays: [TimeInterval] = [60, 120, 240, 480, 900, 900, 900, 900, 900]
        for expected in delays {
            let began = policy.beginAttempt(at: time)
            #expect(began)
            policy.recordFailure(transient, at: time)
            let deadline = try #require(policy.retryNotBefore)
            #expect(deadline.timeIntervalSince(time) == expected)
            #expect(!policy.canAttempt(at: deadline.addingTimeInterval(-0.001)))
            #expect(policy.canAttempt(at: deadline))
            time = deadline
        }
    }

    @Test func secondaryRateLimitsWaitAtLeastAMinuteAndIgnoreUnexhaustedPrimaryReset() throws {
        var policy = GitHubBackoffPolicy()
        let reset = now.addingTimeInterval(3600)
        policy.recordFailure(GitHubAPIError(statusCode: 200, kind: .rateLimited,
                                           rateLimitReset: reset, rateLimitRemaining: 4953), at: now)
        #expect(policy.retryNotBefore == now.addingTimeInterval(60))
        let next = try #require(policy.retryNotBefore)
        let began = policy.beginAttempt(at: next)
        #expect(began)
        policy.recordFailure(GitHubAPIError(statusCode: 429, kind: .rateLimited), at: next)
        #expect(policy.retryNotBefore == next.addingTimeInterval(120))
    }

    @Test func retryAfterAndExhaustedPrimaryResetHaveSafetyMarginAndAreNeverCapped() {
        var policy = GitHubBackoffPolicy()
        policy.recordFailure(GitHubAPIError(statusCode: 429, kind: .rateLimited,
                                           retryAfter: now.addingTimeInterval(2000),
                                           rateLimitReset: now.addingTimeInterval(3600), rateLimitRemaining: 0), at: now)
        #expect(policy.retryNotBefore == now.addingTimeInterval(3602))
        var retryOnly = GitHubBackoffPolicy()
        retryOnly.recordFailure(GitHubAPIError(statusCode: 503, kind: .transient,
                                              retryAfter: now.addingTimeInterval(2000)), at: now)
        #expect(retryOnly.retryNotBefore == now.addingTimeInterval(2002))
    }

    @Test func primaryResetIsRespectedWhenRateErrorOmitsRemainingHeader() {
        var policy = GitHubBackoffPolicy()
        policy.recordFailure(GitHubAPIError(statusCode: 200, kind: .rateLimited,
                                           rateLimitReset: now.addingTimeInterval(3600)), at: now)
        #expect(policy.retryNotBefore == now.addingTimeInterval(3602))
    }

    @Test func expiredHeadersStillUsePositiveExponentialDelay() {
        var policy = GitHubBackoffPolicy()
        policy.recordFailure(GitHubAPIError(statusCode: 429, kind: .rateLimited,
                                           retryAfter: now.addingTimeInterval(-60),
                                           rateLimitReset: now.addingTimeInterval(-30), rateLimitRemaining: 0), at: now)
        #expect(policy.retryNotBefore == now.addingTimeInterval(60))
    }

    @Test func manualRefreshPauseResumeAndRestartCannotBypassAnActiveDeadline() throws {
        var policy = GitHubBackoffPolicy()
        policy.recordFailure(transient, at: now)
        let deadline = try #require(policy.retryNotBefore)
        let manual = policy.beginAttempt(at: now)
        let paused = policy.beginAttempt(at: now, paused: true)
        let resumed = policy.beginAttempt(at: now, paused: false)
        #expect(!manual && !paused && !resumed)
        #expect(policy.retryNotBefore == deadline)
        let pausedAtDeadline = policy.beginAttempt(at: deadline, paused: true)
        let refreshingAtDeadline = policy.beginAttempt(at: deadline, isRefreshing: true)
        #expect(!pausedAtDeadline && !refreshingAtDeadline)
        let began = policy.beginAttempt(at: deadline)
        #expect(began)
        #expect(policy.retryNotBefore == nil)
    }

    @Test func cancellationsAndPermissionErrorsDoNotCreateOrShortenRetrySchedules() throws {
        var policy = GitHubBackoffPolicy()
        let permission = APIError.github(GitHubAPIError(statusCode: 403, kind: .permissionDenied))
        policy.recordFailure(permission, at: now)
        #expect(policy.retryNotBefore == nil)
        policy.recordFailure(CancellationError(), at: now)
        #expect(policy.retryNotBefore == nil)
        policy.recordFailure(transient, at: now)
        let deadline = try #require(policy.retryNotBefore)
        policy.recordFailure(CancellationError(), at: now)
        policy.recordFailure(permission, at: now)
        #expect(policy.retryNotBefore == deadline)
        let began = policy.beginAttempt(at: deadline)
        #expect(began)
        policy.recordFailure(transient, at: deadline)
        #expect(policy.retryNotBefore == deadline.addingTimeInterval(120))
    }

    @Test func successfulRecoveryClearsDeadlineAndRestartsFailureProgression() throws {
        var policy = GitHubBackoffPolicy()
        policy.recordFailure(transient, at: now)
        let deadline = try #require(policy.retryNotBefore)
        let began = policy.beginAttempt(at: deadline)
        #expect(began)
        policy.recordSuccess()
        #expect(policy.retryNotBefore == nil)
        #expect(policy.canAttempt(at: deadline))
        policy.recordFailure(transient, at: deadline)
        #expect(policy.retryNotBefore == deadline.addingTimeInterval(60))
    }

    @Test(arguments: [(15.0, 30.0), (120.0, 240.0), (3600.0, 3600.0)])
    func failuresNeverPollFasterThanConfigured(interval: TimeInterval, secondDelay: TimeInterval) throws {
        var policy = GitHubBackoffPolicy()
        policy.recordFailure(transient, at: now, interval: interval)
        let deadline = try #require(policy.retryNotBefore)
        #expect(!policy.canAttempt(at: now.addingTimeInterval(interval - 0.001)))
        #expect(deadline == now.addingTimeInterval(interval))
        let began = policy.beginAttempt(at: deadline)
        #expect(began)
        policy.recordFailure(transient, at: deadline, interval: interval)
        #expect(policy.retryNotBefore == deadline.addingTimeInterval(secondDelay))
    }

    @Test func retryAfterParsesSecondsAndHTTPDatesWithoutLosingPrecision() {
        #expect(GraphQL.parseRetryAfter("120", now: now) == now.addingTimeInterval(120))
        #expect(GraphQL.parseRetryAfter(" 0.5 ", now: now) == now.addingTimeInterval(0.5))
        #expect(GraphQL.parseRetryAfter("Wed, 21 Oct 2015 07:28:00 GMT", now: now)
                == Date(timeIntervalSince1970: 1445412480))
        #expect(GraphQL.parseRetryAfter(nil, now: now) == nil)
        #expect(GraphQL.parseRetryAfter("not a deadline", now: now) == nil)
        #expect(GraphQL.parseRetryAfter("-1", now: now) == nil)
        #expect(GraphQL.parseRetryAfter("inf", now: now) == nil)
    }
}
