// Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import pitstop.database;

import ballerina/http;
import ballerina/lang.runtime;
import ballerina/log;
import ballerina/random;
import ballerina/time;

// Indexing everything again, so titles and text that changed since (a new company name, say) are read fresh. Each item is written over
// its old copy: the old copy stays searchable until the new one is stored. An item that cannot be indexed again loses its old copy,
// so the old wording can never be found, and is listed with the reason under Unindexed content.
//
// Only one run goes at a time across every copy of the backend: the run is one row in the database (smart_search_reindex_run), which
// any copy can start, stop and show, and whose owner keeps giving a sign of life.

# Asks the search service for its size and speed.
#
# + return - What it answered, or an error if it could not be asked (or it does not have its latest update)
isolated function getIndexTotals() returns IndexTotals|error {
    http:Client serviceClient = check getStatusClient();
    return serviceClient->get("/index-stats");
}

# Asks the search service about the items in progress: which are running, which had a job that died, and which really stored
# their version.
#
# + items - The items sent and not yet finished
# + return - What it answered, or an error if it could not be asked
isolated function getRunningDocuments(ReindexItem[] items) returns RunningDocuments|error {
    http:Client serviceClient = check getStatusClient();
    map<int> generations = {};
    foreach ReindexItem item in items {
        generations[item.contentId.toString()] = item.generation;
    }
    return serviceClient->post("/documents/running",
            {documentIds: from ReindexItem item in items select item.contentId.toString(), generations});
}

// ---- The shared run: one row in the database that every copy of the backend reads and writes.

# Claims this copy's own run slot for indexing everything again, after the shared run was taken in the database.
#
# + owner - The name of the run
# + return - False if a run was already active in this copy - nothing changed
isolated function tryStartReindexRun(string owner) returns boolean {
    lock {
        if activeBulkRun is BulkRunScope {
            return false;
        }
        activeBulkRun = {contentType: (), contentSubtype: (), maxCount: (), submitted: 0, retryFailed: false, visibility: (),
            reindexAll: true, reindexOwner: owner};
        return true;
    }
}

# The name of the run that is going in this copy of the backend.
#
# + return - The name, or nothing when it is not running an index-everything-again run
isolated function localReindexOwner() returns string? {
    lock {
        BulkRunScope? scope = activeBulkRun;
        return scope is BulkRunScope && scope.reindexAll ? scope.reindexOwner : ();
    }
}

# Adds to how far the shared run has got. Only the copy that runs it counts.
#
# + done - How many items were just finished and confirmed
# + failed - How many were just found not to have finished
isolated function addReindexProgress(int done, int failed) {
    string? owner = localReindexOwner();
    if owner is () {
        return;
    }
    error? added = database:addReindexRunProgress(owner, done, failed);
    if added is error {
        log:printWarn("Smart Search: could not record the progress of indexing everything again", added);
    }
}

# Asks the shared run to stop sending more, from whichever copy of the backend was asked. What is already being indexed finishes.
#
# + return - False when no run is going
public isolated function requestReindexStop() returns boolean {
    boolean|error asked = database:stopReindexRun(REINDEX_RUN_STALE_SECONDS);
    if asked is error {
        log:printWarn("Smart Search: could not ask the re-index run to stop", asked);
        return false;
    }
    return asked;
}

# Where the shared run stands, from the database.
#
# + return - The state, or nothing when it cannot be read (for instance the table is not there yet)
isolated function readReindexRun() returns database:ReindexRunState? {
    database:ReindexRunState|error state = database:getReindexRunState(REINDEX_RUN_STALE_SECONDS);
    if state is error {
        log:printDebug("Smart Search: could not read the shared re-index run", state);
        return ();
    }
    return state;
}

# Whether an admin asked the shared run to stop.
#
# + return - True once asked
isolated function isReindexStopRequested() returns boolean {
    database:ReindexRunState? state = readReindexRun();
    return state is database:ReindexRunState && state.stopRequested == 1;
}

# How far the shared run has got, whichever copy of the backend runs it.
#
# + return - The progress, or nothing when no run is going
isolated function currentReindexProgress() returns ReindexProgress? {
    database:ReindexRunState? state = readReindexRun();
    if state is database:ReindexRunState && state.live == 1 {
        return {total: state.total, done: state.done, failed: state.failed, stopping: state.stopRequested == 1};
    }
    return ();
}

# Whether the run of indexing everything again is going, in any copy of the backend.
#
# + return - True if it is
isolated function reindexRunIsLive() returns boolean {
    return currentReindexProgress() is ReindexProgress;
}

// ---- Working out and starting a run

# At least how long indexing these items again takes. Only the time spent embedding is counted: one piece every
# `spacingSeconds` for each document being indexed at once, so the real time can be longer but not shorter.
#
# + items - How many items will be indexed again
# + documents - How many documents the index holds
# + chunks - How many pieces the index holds
# + spacingSeconds - How long the service waits between two pieces
# + workers - How many documents the service indexes at once
# + return - Minutes, rounded up; 0 when there is nothing to do or nothing to go by
public isolated function reindexMinutesAtLeast(int items, int documents, int chunks, decimal spacingSeconds, int workers)
        returns int {
    if items <= 0 || documents <= 0 || chunks <= 0 {
        return 0;
    }
    int parallel = int:min(int:max(workers, 1), REINDEX_MAX_IN_FLIGHT);
    decimal pieces = <decimal>items * <decimal>chunks / <decimal>documents;
    decimal minutes = pieces * spacingSeconds / <decimal>parallel / 60d;
    int whole = <int>minutes.floor();
    return minutes > <decimal>whole ? whole + 1 : int:max(whole, 1);
}

# What to do about one item that was sent to be indexed again, from what the search service says about it.
#
# + completed - Whether its job, or a later one, really stored its version
# + interrupted - Whether its job died with the service
# + runningNow - Whether it shows as running at this check
# + ageSeconds - How long ago it was sent
# + return - "done" when its version was stored. "interrupted" when its job died. "gave_up" when it has run for too long.
#            "waiting" when it is running. "check" when it is not running and nothing says how it went: read its failure, and
#            if there is none keep waiting. "lost" when that has lasted so long that the job must have been lost.
public isolated function reindexVerdict(boolean completed, boolean interrupted, boolean runningNow, decimal ageSeconds)
        returns ReindexVerdict {
    if completed {
        return "done";
    }
    if interrupted {
        return "interrupted";
    }
    if runningNow {
        return ageSeconds >= REINDEX_ITEM_MAX_WAIT_SECONDS ? "gave_up" : "waiting";
    }
    return ageSeconds >= REINDEX_LOST_AFTER_SECONDS ? "lost" : "check";
}

# Whether this content can be indexed at all, by what it links to. Tiles, videos and anything else Smart Search cannot read are not.
#
# + candidate - The content
# + return - True if it can be indexed
isolated function isReindexable(database:ReindexCandidate candidate) returns boolean {
    string? link = indexingLinkFor(candidate.contentType, candidate.contentSubtype, candidate.contentLink,
            candidate.transcriptLink);
    return link is string
        && isContentLinkIndexable(candidate.contentType, candidate.contentSubtype, candidate.transcriptLink, link);
}

# How many items a run that began at this moment would index: everything that can be indexed, whether it is indexed now or not.
#
# + startedAt - When the run began, in Unix seconds
# + return - The count, or an error if the database could not be read
isolated function countReindexable(int startedAt) returns int|error {
    int count = 0;
    int cursor = 0;
    while true {
        database:ReindexCandidate[] page = check database:getReindexCandidates(cursor, startedAt, REINDEX_COUNT_PAGE_SIZE);
        if page.length() == 0 {
            return count;
        }
        foreach database:ReindexCandidate candidate in page {
            if isReindexable(candidate) {
                count += 1;
            }
        }
        cursor = page[page.length() - 1].contentId;
    }
}

# What indexing everything again would involve, for the confirmation an admin sees first.
#
# + return - The numbers, or an error if the database could not be read
public isolated function getReindexEstimate() returns ReindexEstimate|error {
    int startedAt = check database:getDatabaseClock();
    int items = check countReindexable(startedAt);
    int? minutes = ();
    IndexTotals|error totals = getIndexTotals();
    if totals is IndexTotals {
        int atLeast = reindexMinutesAtLeast(items, totals.documents, totals.chunks, totals.embedSpacingSeconds, totals.workers);
        // Nothing indexed yet to judge the size of a document by: no time is better than a made-up one.
        minutes = atLeast > 0 ? atLeast : ();
    } else {
        log:printWarn("Smart Search: could not read the index size for the re-index estimate", totals);
    }
    // Whether a run is going: in this copy, or the run of indexing everything again in any copy.
    return {itemsToReindex: items, estimatedMinutes: minutes, running: isBulkIndexRunning() || reindexRunIsLive()};
}

# A name for this run that no other copy of the backend has.
#
# + startedAt - When the run begins, in Unix seconds
# + return - The name
isolated function newRunOwner(int startedAt) returns string {
    int|error chance = random:createIntInRange(100000, 1000000);
    return string `${startedAt}-${chance is int ? chance : 0}`;
}

# Starts indexing everything again, in the background: what is indexed, what is not indexed yet and what failed. Not while another run of
# this kind is going in any copy of the backend. (A normal "Index everything" run only lives in the memory of the copy running it, so one
# going in another copy is not seen here; the two would only send some of the same items twice.)
#
# + requestedBy - Email of the admin who started it, for the logs
# + return - Whether it started, and if not, why
public isolated function startReindexAll(string? requestedBy) returns ReindexStartResult {
    // Asked first, so a service without its latest update is found out before anything is claimed or sent.
    IndexTotals|error totals = getIndexTotals();
    if totals is error {
        log:printWarn("Smart Search: not re-indexing, the search service did not answer its size check", totals);
        return {started: false, reason: REINDEX_SERVICE_NOT_READY};
    }
    if !totals.completions {
        return {started: false, reason: REINDEX_SERVICE_NOT_READY};
    }
    int|error startedAt = database:getDatabaseClock();
    int|error items = startedAt is int ? countReindexable(startedAt) : startedAt;
    if items is error || startedAt is error {
        log:printWarn("Smart Search: not re-indexing, could not read the database");
        return {started: false, reason: "Could not read what is to be indexed. Please try again."};
    }
    if items == 0 {
        return {started: false, reason: REINDEX_NOTHING_DUE};
    }
    // The one place that decides, for every copy of the backend: whoever changes the row owns the run.
    string owner = newRunOwner(startedAt);
    boolean|error claimed = database:claimReindexRun(owner, startedAt, items, REINDEX_RUN_STALE_SECONDS);
    if claimed is error {
        log:printWarn("Smart Search: not re-indexing, could not take the shared run", claimed);
        return {started: false, reason: REINDEX_DATABASE_NOT_READY};
    }
    if !claimed {
        return {started: false, reason: REINDEX_ALREADY_RUNNING};
    }
    if !tryStartReindexRun(owner) {
        finishSharedRun(owner);
        return {started: false, reason: REINDEX_ALREADY_RUNNING};
    }
    _ = start runReindexInBackground(requestedBy, startedAt, owner);
    return {started: true, items};
}

# Tells the other copies of the backend that this one is still running the shared run. A failure is not news: the check at the top of
# the loop says whether the run is still this copy's.
#
# + owner - The name of the run
isolated function giveSignOfLife(string owner) {
    boolean|error alive = database:heartbeatReindexRun(owner);
    if alive is error {
        log:printDebug("Smart Search: could not give a sign of life for the re-index run", alive);
    }
}

# Ends the shared run, so another can start.
#
# + owner - The copy that ran it
isolated function finishSharedRun(string owner) {
    error? finished = database:finishReindexRun(owner);
    if finished is error {
        log:printWarn("Smart Search: could not end the shared re-index run, it ends by itself after a while", finished);
    }
}

# Runs the re-index and always frees the run afterwards, even if it failed unexpectedly.
#
# + requestedBy - Email of the admin who started it, for the logs
# + startedAt - When the run began, in Unix seconds: what was indexed before then is still to do
# + owner - The name of this run
isolated function runReindexInBackground(string? requestedBy, int startedAt, string owner) {
    log:printInfo(string `Smart Search: indexing everything again, started by ${requestedBy ?: "unknown"}`);
    map<ReindexItem> inFlight = {};
    error? result = trap runReindexLoop(requestedBy, startedAt, owner, inFlight);
    if result is error {
        log:printError("Smart Search: indexing everything again failed unexpectedly", result);
    }
    giveBackUnfinished(inFlight, startedAt);
    ReindexProgress? progress = currentReindexProgress();
    if progress is ReindexProgress {
        log:printInfo(string `Smart Search: indexing everything again finished, ${progress.done} of ${progress.total} `
                + string `confirmed, ${progress.failed} not`);
    }
    finishSharedRun(owner);
    clearBulkIndexRun();
}

# Sends every item that can be indexed and that the run has not done yet, one after another, with at most REINDEX_MAX_IN_FLIGHT being
# indexed at once, waits for each to finish, then reads what came of it. Stops when nothing is left, when an admin asks, when the search
# service or the database cannot be reached, or when another copy has taken the run over.
#
# + requestedBy - Email of the admin who started it, for the logs
# + startedAt - When the run began, in Unix seconds: what was indexed before then is still to do
# + owner - The name of this run
# + inFlight - The items sent and not yet finished, kept by the caller so that whatever is left when the loop ends, however it ends,
#              can be handed back
isolated function runReindexLoop(string? requestedBy, int startedAt, string owner, map<ReindexItem> inFlight) {
    database:ReindexCandidate[] queue = [];
    int cursor = 0;
    boolean exhausted = false;
    int contactFailures = 0;

    while true {
        // A sign of life for the other copies, and a look at whether an admin asked to stop, from any of them.
        boolean|error alive = database:heartbeatReindexRun(owner);
        if alive is boolean && !alive {
            log:printWarn("Smart Search: another copy took over the re-index run, stopping this one");
            break;
        }
        boolean stopRequested = isReindexStopRequested();

        // Send more, while there is room and a reason to.
        while !exhausted && !stopRequested && inFlight.length() < REINDEX_MAX_IN_FLIGHT {
            if queue.length() == 0 {
                database:ReindexCandidate[]|error page = database:getReindexCandidates(cursor, startedAt, REINDEX_PAGE_SIZE);
                if page is error {
                    // The database, not the search service, but the same answer: wait and ask again, and give up after a while.
                    log:printWarn("Smart Search: could not read what is due to be indexed again", page);
                    contactFailures += 1;
                    if contactFailures >= REINDEX_MAX_CONTACT_FAILURES {
                        log:printWarn("Smart Search: the database could not be read again and again, stopping this run");
                        exhausted = true;
                    } else {
                        runtime:sleep(REINDEX_CONTACT_RETRY_SECONDS);
                    }
                    break;
                }
                if page.length() == 0 {
                    exhausted = true;
                    break;
                }
                queue = page;
                cursor = page[page.length() - 1].contentId;
            }
            database:ReindexCandidate candidate = queue.remove(0);
            if !isReindexable(candidate) {
                continue;
            }
            int contentId = candidate.contentId;
            // Sending can take a while (it may wait for the lock an admin's edit holds), so the other copies are told this one is alive.
            giveSignOfLife(owner);
            ReindexSendResult sent = sendForReindex(contentId, candidate.indexedAt, requestedBy, startedAt);
            giveSignOfLife(owner);
            ReindexSent outcome = sent.outcome;
            if outcome == "refused" {
                // The service turned it away and saved why, so the reason can be read. If it cannot be read, something between the
                // two answered instead, and that is the service not being reachable.
                string? reason = readReindexFailure(contentId);
                if reason is string {
                    contactFailures = 0;
                    failReindexedItem(contentId, reason);
                } else {
                    giveBackClaim(contentId, candidate.indexedAt, startedAt);
                    outcome = "unreachable";
                }
            }
            if outcome == "sent" {
                contactFailures = 0;
                inFlight[contentId.toString()] = {contentId, sentAt: time:utcNow(), generation: sent.generation,
                    previousIndexedAt: candidate.indexedAt};
            } else if outcome == "unreachable" {
                // Not lost: it goes back to the front, and is tried again once the service has had time to come back.
                queue.unshift(candidate);
                contactFailures += 1;
                if contactFailures >= REINDEX_MAX_CONTACT_FAILURES {
                    log:printWarn("Smart Search: the search service could not be reached again and again, stopping this run");
                    exhausted = true;
                } else {
                    runtime:sleep(REINDEX_CONTACT_RETRY_SECONDS);
                }
                break;
            }
        }

        if inFlight.length() == 0 {
            if exhausted || stopRequested {
                break;
            }
            continue;
        }

        runtime:sleep(REINDEX_POLL_SECONDS);
        ReindexItem[] waiting = inFlight.toArray();
        RunningDocuments|error answer = getRunningDocuments(waiting);
        if answer is error {
            contactFailures += 1;
            log:printWarn("Smart Search: could not check which documents are being indexed", answer);
            if contactFailures >= REINDEX_MAX_CONTACT_FAILURES {
                log:printWarn("Smart Search: could not check progress again and again, stopping this run");
                break;
            }
            // Nothing is decided on a failed check: each item stays as it was until the service answers again.
            runtime:sleep(REINDEX_CONTACT_RETRY_SECONDS);
            continue;
        }
        contactFailures = 0;
        foreach ReindexItem item in waiting {
            string id = item.contentId.toString();
            decimal age = time:utcDiffSeconds(time:utcNow(), item.sentAt);
            ReindexVerdict verdict = reindexVerdict(answer.completed.indexOf(id) is int, answer.interrupted.indexOf(id) is int,
                    answer.running.indexOf(id) is int, age);
            if verdict == "waiting" {
                continue;
            }
            if verdict == "check" {
                // Not running and nothing stored: it failed (its status says why), or it has not started, or it was lost.
                string? reason = readReindexFailure(item.contentId);
                if reason is () {
                    continue;
                }
                _ = inFlight.remove(id);
                failReindexedItem(item.contentId, reason);
                continue;
            }
            _ = inFlight.remove(id);
            if verdict == "done" {
                markReindexDone(item.contentId);
            } else if verdict == "interrupted" {
                log:printWarn(string `Smart Search: content ${item.contentId} was being indexed when the search service restarted`);
                failReindexedItem(item.contentId, REINDEX_INTERRUPTED_REASON);
            } else if verdict == "lost" {
                log:printWarn(string `Smart Search: the indexing of content ${item.contentId} was lost, nothing came of it`);
                failReindexedItem(item.contentId, REINDEX_LOST_REASON);
            } else {
                log:printWarn(string `Smart Search: content ${item.contentId} was still being indexed after half an hour`);
                failReindexedItem(item.contentId, REINDEX_NOT_CONFIRMED_REASON);
            }
        }
    }
}

# Sends one item to be indexed again, over its old copy. Shares reindexRuns with an admin's edit and retry, so it never
# overlaps one, and reads the item again just before, so an edit made since is indexed as it now is.
#
# + contentId - The content to index again
# + previousIndexedAt - When it was confirmed indexed before the run, in Unix seconds, or nothing when it was not indexed
# + requestedBy - Email of the admin who started the run, for the logs
# + startedAt - When the run began, in Unix seconds
# + return - How it went, and the number the service gave the job when it was accepted
isolated function sendForReindex(int contentId, int? previousIndexedAt, string? requestedBy, int startedAt)
        returns ReindexSendResult {
    lock {
        reindexRuns += 1;

        database:IndexingInfo?|error current = database:getIndexingInfo(contentId);
        if current is error {
            log:printWarn("Smart Search: could not look up content to index again", current, contentId = contentId);
            return {outcome: "skipped"};
        }
        if current is () {
            return {outcome: "skipped"};
        }
        string? link = indexingLinkFor(current.contentType, current.contentSubtype, current.contentLink,
                current.transcriptLink);
        if link is () || !isContentLinkIndexable(current.contentType, current.contentSubtype, current.transcriptLink, link) {
            return {outcome: "skipped"};
        }
        http:Client|error ingestClient = getIngestClient();
        if ingestClient is error {
            return {outcome: "unreachable"};
        }
        // Claimed first, so it is not done twice in this run. What was indexed has its indexed time moved to now, which holds even
        // across copies of the backend. What was not indexed is reserved, as any index run does, which also lists it as in progress.
        boolean|error claimed = previousIndexedAt is int
            ? database:claimReindexItem(contentId, startedAt) : reserveForBackfill(contentId);
        if claimed is error {
            log:printWarn("Smart Search: could not claim content to index it again", claimed, contentId = contentId);
            return {outcome: "unreachable"};
        }
        if !claimed {
            return {outcome: "skipped"};
        }
        DriveLinkIngestRequest payload = {
            driveLink: link,
            title: current.description,
            contentId: contentId.toString(),
            displayLink: displayLinkFor(current.contentType, current.contentSubtype, current.contentLink,
                    current.transcriptLink),
            adminEmail: requestedBy
        };
        http:Response|http:ClientError response = ingestClient->post("/ingest-drive-link", payload);
        if response is http:ClientError {
            log:printWarn("Smart Search: could not reach the indexing service to index content again", response,
                    contentId = contentId);
            giveBackClaim(contentId, previousIndexedAt, startedAt);
            return {outcome: "unreachable"};
        }
        if response.statusCode >= 200 && response.statusCode < 300 {
            // The number the service gave the job is what lets the run ask later whether that job really stored its version.
            json|error body = response.getJsonPayload();
            if body is map<json> {
                json generation = body["generation"];
                if generation is int {
                    return {outcome: "sent", generation};
                }
            }
            log:printWarn("Smart Search: the indexing service did not say which job it started, treating it as not reached",
                    contentId = contentId);
            giveBackClaim(contentId, previousIndexedAt, startedAt);
            return {outcome: "unreachable"};
        }
        // The service turns an item away itself (400: the file is too big, can't be read or is not shared; 502: Drive could not
        // be asked), with a JSON answer that has a "detail", and saves why. Any other answer says nothing about this item (a login
        // problem, a gateway in between that answers 502 while the service restarts), so it is given back and counted as the
        // service not being reachable, which stops the run if it keeps happening.
        if response.statusCode == 400 || response.statusCode == 502 {
            json|error body = response.getJsonPayload();
            if body is map<json> && body.hasKey("detail") {
                return {outcome: "refused"};
            }
        }
        log:printWarn(string `Smart Search: the indexing service answered ${response.statusCode} to indexing content again`,
                contentId = contentId);
        giveBackClaim(contentId, previousIndexedAt, startedAt);
        return {outcome: "unreachable"};
    }
}

# Gives a claimed item back, because it was not sent after all: what was indexed gets back the time it was indexed, and what was not
# indexed is no longer reserved.
#
# + contentId - The content
# + previousIndexedAt - When it was confirmed indexed before the run, in Unix seconds, or nothing when it was not indexed
# + startedAt - When the run began, in Unix seconds
isolated function giveBackClaim(int contentId, int? previousIndexedAt, int startedAt) {
    if previousIndexedAt is () {
        releaseBackfillReservation(contentId);
        return;
    }
    error? released = database:releaseReindexClaim(contentId, previousIndexedAt, startedAt);
    if released is error {
        log:printWarn("Smart Search: could not give content back after it was not sent", released, contentId = contentId);
    }
}

# Why the search service says an item failed to index, when it does.
#
# + contentId - The content
# + return - The reason, or nothing when it says none or could not be asked (it is asked again at the next check)
isolated function readReindexFailure(int contentId) returns string? {
    http:Client|error serviceClient = getStatusClient();
    if serviceClient is error {
        return ();
    }
    IndexStatusResponse|http:ClientError status = serviceClient->get(string `/documents/${contentId}/status`);
    if status is http:ClientError {
        log:printWarn("Smart Search: could not read why indexing content again did not finish", status, contentId = contentId);
        return ();
    }
    return status.errorMessage;
}

# Hands back every item still in progress when the run ended, however it ended. Nothing is known about how they went, so what was
# indexed gets back the time it had, and it shows again as not done; what was not indexed is no longer reserved. Their jobs may still
# finish on their own.
#
# + inFlight - The items sent and not yet finished
# + startedAt - When the run began, in Unix seconds
isolated function giveBackUnfinished(map<ReindexItem> inFlight, int startedAt) {
    foreach ReindexItem item in inFlight.toArray() {
        log:printWarn(string `Smart Search: the run ended while content ${item.contentId} was still being indexed, handing it back`);
        giveBackClaim(item.contentId, item.previousIndexedAt, startedAt);
        _ = inFlight.remove(item.contentId.toString());
    }
}

# Records an item that was indexed again: its version was really stored.
#
# + contentId - The content
isolated function markReindexDone(int contentId) {
    error? clearError = database:clearSmartSearchIndexFailure(contentId);
    if clearError is error {
        log:printWarn("Smart Search: could not clear an old failure after indexing content again", clearError,
                contentId = contentId);
    }
    releaseBackfillReservation(contentId);
    // What was indexed before had its indexed time moved to now when the run claimed it; this is what marks what was not. If it fails,
    // the item is still indexed, and the regular check that confirms indexed content marks it later.
    error? markError = database:setSmartSearchIndexedAt(contentId);
    if markError is error {
        log:printWarn("Smart Search: could not refresh the time content was indexed again", markError, contentId = contentId);
    }
    addReindexProgress(1, 0);
}

# Fails an item that could not be indexed again: its old entry is taken out of search, so the old wording can never be found, and
# the reason is saved, which lists it under Unindexed content, where it can be retried. Shares reindexRuns with an admin's edit and
# retry, so it never overlaps one.
#
# + contentId - The content that could not be indexed again
# + reason - Why, in words for the admin
isolated function failReindexedItem(int contentId, string reason) {
    lock {
        reindexRuns += 1;

        releaseBackfillReservation(contentId);
        // Deleted while it was being indexed: there is nothing to list, and its entries go with the deletion.
        database:IndexingInfo?|error current = database:getIndexingInfo(contentId);
        if current is () {
            return;
        }
        string saved = reason;
        if !clearIndexedEntries(contentId) {
            log:printWarn("Smart Search: could not remove the old entry of content that failed to index again",
                    contentId = contentId);
            saved = reason + REINDEX_OLD_ENTRY_KEPT_SUFFIX;
        }
        error? clearIndexedAtError = database:clearSmartSearchIndexedAt(contentId);
        if clearIndexedAtError is error {
            log:printWarn("Smart Search: could not clear the indexed time of content that failed to index again",
                    clearIndexedAtError, contentId = contentId);
        }
        recordIndexFailure(contentId, saved);
    }
    addReindexProgress(0, 1);
}
