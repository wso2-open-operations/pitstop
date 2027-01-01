# Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
#
# WSO2 LLC. licenses this file to you under the Apache License,
# Version 2.0 (the "License"); you may not use this file except
# in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing,
# software distributed under the License is distributed on an
# "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
# KIND, either express or implied.  See the License for the
# specific language governing permissions and limitations
# under the License.

"""Which documents are being indexed right now, and how big the index is: the two read-only answers the backend uses to
pace and to describe indexing everything again. Needs TEST_POSTGRES_DSN."""

import pytest

pytestmark = pytest.mark.db

STALE = 180
DIMENSION = 768


def store_two_chunks(vs, document_id):
    vector = [0.0] * DIMENSION
    vector[7] = 1.0
    generation = vs.claim_generation(document_id)
    return vs.store_chunks_if_current(
        [vector, vector], ["one", "two"], "Title", [1, 1], document_id, generation, "Page", "pdf", "Library",
        "https://drive.google.com/file/d/abc/view", [None, None],
    )


def store_two_chunks_at(vs, document_id, generation):
    vector = [0.0] * DIMENSION
    vector[7] = 1.0
    return vs.store_chunks_if_current(
        [vector, vector], ["one", "two"], "Title", [1, 1], document_id, generation, "Page", "pdf", "Library",
        "https://drive.google.com/file/d/abc/view", [None, None],
    )


@pytest.fixture
def document(new_id, vs):
    document_id = new_id()
    yield document_id
    vs.delete_document(document_id)
    with vs._pool.connection() as conn:
        conn.execute("DELETE FROM index_jobs WHERE document_id = %s", (document_id,))


# ---- running_index_jobs


def test_a_document_with_a_live_job_is_running_and_one_without_is_not(vs, new_id, document):
    other = new_id()
    vs.start_index_job(document, vs.claim_generation(document))
    assert vs.running_index_jobs([document, other], STALE) == [document]


def test_a_finished_job_is_no_longer_running(vs, document):
    generation = vs.claim_generation(document)
    vs.start_index_job(document, generation)
    vs.finish_index_job(document, generation)
    assert vs.running_index_jobs([document], STALE) == []


def test_a_job_that_stopped_refreshing_its_mark_is_not_counted_as_running(vs, document):
    vs.start_index_job(document, vs.claim_generation(document))
    with vs._pool.connection() as conn:
        conn.execute("UPDATE index_jobs SET heartbeat_at = now() - interval '1 hour' WHERE document_id = %s", (document,))
    assert vs.running_index_jobs([document], STALE) == []


def test_an_empty_list_asks_nothing_and_answers_nothing(vs):
    assert vs.running_index_jobs([], STALE) == []


# ---- interrupted_index_jobs


def test_a_job_that_died_is_interrupted_and_a_live_one_is_not(vs, new_id, document):
    live = new_id()
    vs.start_index_job(document, vs.claim_generation(document))
    vs.start_index_job(live, vs.claim_generation(live))
    with vs._pool.connection() as conn:
        conn.execute("UPDATE index_jobs SET heartbeat_at = now() - interval '1 hour' WHERE document_id = %s", (document,))
    try:
        assert vs.interrupted_index_jobs([document, live], STALE) == [document]
        assert vs.running_index_jobs([document, live], STALE) == [live]
    finally:
        vs.finish_index_job(live, vs.claim_generation(live) - 1)
        with vs._pool.connection() as conn:
            conn.execute("DELETE FROM index_jobs WHERE document_id = %s", (live,))


def test_the_mark_of_an_older_dead_job_is_not_the_death_of_a_newer_one(vs, document):
    older = vs.claim_generation(document)
    vs.start_index_job(document, older)
    with vs._pool.connection() as conn:
        conn.execute("UPDATE index_jobs SET heartbeat_at = now() - interval '1 hour' WHERE document_id = %s", (document,))
    newer = vs.claim_generation(document)  # accepted, but no worker has picked it up yet
    assert vs.interrupted_index_jobs([document], STALE, {document: newer}) == []
    assert vs.interrupted_index_jobs([document], STALE, {document: older}) == [document]
    assert vs.interrupted_index_jobs([document], STALE) == [document]  # nothing said about which job: as before


def test_a_finished_job_and_an_unknown_document_are_not_interrupted(vs, new_id, document):
    generation = vs.claim_generation(document)
    vs.start_index_job(document, generation)
    vs.finish_index_job(document, generation)
    assert vs.interrupted_index_jobs([document, new_id()], STALE) == []
    assert vs.interrupted_index_jobs([], STALE) == []


# ---- completed_index_jobs: a version really stored


def test_a_stored_version_leaves_a_note_for_its_generation_and_later_ones_are_not_claimed(vs, document):
    generation = vs.claim_generation(document)
    assert store_two_chunks_at(vs, document, generation)
    assert vs.completed_index_jobs({document: generation}) == [document]
    assert vs.completed_index_jobs({document: generation - 1}) == [document]
    assert vs.completed_index_jobs({document: generation + 1}) == []


def test_a_job_that_was_accepted_but_never_stored_leaves_no_note(vs, document):
    generation = vs.claim_generation(document)
    assert vs.completed_index_jobs({document: generation}) == []


def test_a_job_that_was_superseded_leaves_no_note(vs, document):
    old = vs.claim_generation(document)
    vs.claim_generation(document)
    assert not store_two_chunks_at(vs, document, old)
    assert vs.completed_index_jobs({document: old}) == []


def test_a_newer_version_counts_for_an_older_job(vs, document):
    old = vs.claim_generation(document)
    newer = vs.claim_generation(document)
    assert store_two_chunks_at(vs, document, newer)
    assert vs.completed_index_jobs({document: old}) == [document]


def test_deleting_a_document_takes_its_note_with_it(vs, document):
    generation = vs.claim_generation(document)
    assert store_two_chunks_at(vs, document, generation)
    vs.delete_document(document)
    assert vs.completed_index_jobs({document: generation}) == []
    assert vs.completed_index_jobs({document: generation - 1}) == []


def test_nothing_asked_nothing_answered(vs):
    assert vs.completed_index_jobs({}) == []


# ---- the endpoint


def test_the_endpoint_names_only_the_documents_with_a_live_job(api, vs, new_id, document):
    other = new_id()
    vs.start_index_job(document, vs.claim_generation(document))
    response = api.post("/documents/running", {"documentIds": [other, document]})
    assert (response.status_code, response.json()) == (200, {"running": [document], "interrupted": [], "completed": []})


def test_the_endpoint_also_names_the_documents_whose_job_died(api, vs, new_id, document):
    vs.start_index_job(document, vs.claim_generation(document))
    with vs._pool.connection() as conn:
        conn.execute("UPDATE index_jobs SET heartbeat_at = now() - interval '1 hour' WHERE document_id = %s", (document,))
    response = api.post("/documents/running", {"documentIds": [new_id(), document]})
    assert (response.status_code, response.json()) == (200, {"running": [], "interrupted": [document], "completed": []})


def test_the_endpoint_names_the_documents_whose_version_was_stored(api, vs, new_id, document):
    generation = vs.claim_generation(document)
    assert store_two_chunks_at(vs, document, generation)
    never = new_id()
    response = api.post("/documents/running", {"documentIds": [document, never], "generations": {document: generation, never: 1}})
    assert (response.status_code, response.json()) == (200, {"running": [], "interrupted": [], "completed": [document]})


def test_the_endpoint_does_not_call_a_queued_job_dead_because_of_an_older_dead_one(api, vs, document):
    older = vs.claim_generation(document)
    vs.start_index_job(document, older)
    with vs._pool.connection() as conn:
        conn.execute("UPDATE index_jobs SET heartbeat_at = now() - interval '1 hour' WHERE document_id = %s", (document,))
    newer = vs.claim_generation(document)
    body = {"documentIds": [document], "generations": {document: newer}}
    assert api.post("/documents/running", body).json() == {"running": [], "interrupted": [], "completed": []}


@pytest.mark.parametrize("value", [0, -1, 2**63, True, "5", 1.5])
def test_the_endpoint_refuses_a_generation_that_is_not_a_whole_number_in_range(api, value):
    assert api.post("/documents/running", {"documentIds": [], "generations": {"5": value}}).status_code == 422


def test_the_endpoint_refuses_a_generation_for_an_id_that_is_not_a_number(api):
    assert api.post("/documents/running", {"documentIds": [], "generations": {"abc": 1}}).status_code == 422


def test_the_endpoint_refuses_an_id_that_is_not_a_number(api):
    assert api.post("/documents/running", {"documentIds": ["12; DROP TABLE chunks"]}).status_code == 422


def test_the_endpoint_refuses_more_than_two_hundred_ids(api):
    assert api.post("/documents/running", {"documentIds": [str(n) for n in range(201)]}).status_code == 422


# ---- the totals


def test_the_totals_count_every_document_and_every_piece(api, vs, document):
    before = api.get("/index-stats").json()
    assert store_two_chunks(vs, document)
    after = api.get("/index-stats").json()
    assert after["documents"] == before["documents"] + 1
    assert after["chunks"] == before["chunks"] + 2


def test_the_totals_also_say_how_fast_the_service_embeds(api):
    body = api.get("/index-stats").json()
    assert body["embedSpacingSeconds"] > 0
    assert body["workers"] >= 1
    assert body["completions"] is True
