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

import pitstop.smartsearch;

import ballerina/test;

// What to do about an item that was sent to be indexed again: [its version was stored, its job died, it is running now, seconds since it was sent].
function verdictCases() returns map<[[boolean, boolean, boolean, decimal], string]> => {
    "its version was stored": [[true, false, false, 40d], "done"],
    "stored, and it no longer runs": [[true, false, false, 5000d], "done"],
    "stored wins over everything else": [[true, true, true, 5000d], "done"],
    "its job died with the service": [[false, true, false, 60d], "interrupted"],
    "running, just sent": [[false, false, true, 5d], "waiting"],
    "running for just under half an hour": [[false, false, true, 1799d], "waiting"],
    "still running after half an hour": [[false, false, true, 1800d], "gave_up"],
    "not running, nothing stored, just sent": [[false, false, false, 5d], "check"],
    "not running, nothing stored, just under ten minutes": [[false, false, false, 599d], "check"],
    "not running, nothing stored, ten minutes": [[false, false, false, 600d], "lost"],
    "not running, nothing stored, an hour": [[false, false, false, 3600d], "lost"]
};

@test:Config {dataProvider: verdictCases}
function testReindexVerdict([boolean, boolean, boolean, decimal] input, string expected) {
    test:assertEquals(smartsearch:reindexVerdict(input[0], input[1], input[2], input[3]), expected);
}

@test:Config {}
function testReindexMinutesAtLeast() {
    // 600 of 1200 documents, 24000 pieces (20 each), one piece a second, two at a time (the search service's three, less the one kept free)
    test:assertEquals(smartsearch:reindexMinutesAtLeast(600, 1200, 24000, 1d, 3), 100);
    // A service with one worker is the limit, not the run's two
    test:assertEquals(smartsearch:reindexMinutesAtLeast(600, 1200, 24000, 1d, 1), 200);
    // More workers than the run uses changes nothing
    test:assertEquals(smartsearch:reindexMinutesAtLeast(600, 1200, 24000, 1d, 8), 100);
    // Rounded up, and never less than a minute when there is something to do
    test:assertEquals(smartsearch:reindexMinutesAtLeast(1, 1, 1, 1d, 3), 1);
    test:assertEquals(smartsearch:reindexMinutesAtLeast(120, 1, 1, 1d, 3), 1);
    test:assertEquals(smartsearch:reindexMinutesAtLeast(121, 1, 1, 1d, 3), 2);
    // Nothing to do, or nothing to go by
    test:assertEquals(smartsearch:reindexMinutesAtLeast(0, 1200, 24000, 1d, 3), 0);
    test:assertEquals(smartsearch:reindexMinutesAtLeast(600, 0, 24000, 1d, 3), 0);
    test:assertEquals(smartsearch:reindexMinutesAtLeast(600, 1200, 0, 1d, 3), 0);
}
