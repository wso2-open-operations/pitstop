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

import pitstop.authorization;

import ballerina/test;

// Who gets the sales preview privilege: a member of any configured preview role, or a user whose email is in the configured preview
// users. Another role, such as the admin role, never stands in for it, and a deployment that leaves both unset gives it to no one.

@test:Config {}
function previewRoleMemberGetsPreview() {
    test:assertTrue(authorization:isPreviewRoleMember("preview-testers", ["everyone", "preview-testers"]));
}

@test:Config {}
function previewRoleIsMatchedExactly() {
    test:assertFalse(authorization:isPreviewRoleMember("preview-testers", ["Preview-Testers"]));
    test:assertFalse(authorization:isPreviewRoleMember("preview-testers", ["preview-tester"]));
}

@test:Config {}
function otherRolesDoNotGetPreview() {
    // An admin who is not in the preview role is not a member.
    test:assertFalse(authorization:isPreviewRoleMember("preview-testers", ["everyone", "sales-admins"]));
}

@test:Config {}
function noGroupsDoNotGetPreview() {
    test:assertFalse(authorization:isPreviewRoleMember("preview-testers", []));
}

function unsetPreviewRoles() returns map<[string]> => {
    "empty": [""],
    "blank": ["   "]
};

@test:Config {dataProvider: unsetPreviewRoles}
function unsetPreviewRoleMatchesNoOne(string previewRole) {
    test:assertFalse(authorization:isPreviewRoleMember(previewRole, ["everyone", ""]));
    test:assertFalse(authorization:isPreviewRoleMember(previewRole, []));
}

@test:Config {}
function anyOfSeveralPreviewRolesGetsPreview() {
    test:assertTrue(authorization:isPreviewRoleMember("preview-a,preview-b", ["everyone", "preview-b"]));
    test:assertTrue(authorization:isPreviewRoleMember("preview-a,preview-b", ["preview-a"]));
}

@test:Config {}
function previewRoleListIgnoresSpacesAndEmptyItems() {
    test:assertTrue(authorization:isPreviewRoleMember(" preview-a , ,preview-b,", ["preview-b"]));
    test:assertFalse(authorization:isPreviewRoleMember(" , ,", ["everyone", ""]));
}

@test:Config {}
function noneOfSeveralPreviewRolesDoesNotGetPreview() {
    test:assertFalse(authorization:isPreviewRoleMember("preview-a,preview-b", ["everyone", "preview-c"]));
}

@test:Config {}
function listedPreviewUserGetsPreview() {
    test:assertTrue(authorization:isPreviewUser("a@example.com,b@example.com", "b@example.com"));
}

@test:Config {}
function previewUserEmailIsMatchedIgnoringCaseAndSpaces() {
    test:assertTrue(authorization:isPreviewUser(" A@Example.com , b@example.com", "a@EXAMPLE.com"));
    test:assertTrue(authorization:isPreviewUser("a@example.com", " a@example.com "));
}

@test:Config {}
function unlistedPreviewUserDoesNotGetPreview() {
    test:assertFalse(authorization:isPreviewUser("a@example.com,b@example.com", "c@example.com"));
    test:assertFalse(authorization:isPreviewUser("a@example.com", "xa@example.com"));
}

@test:Config {}
function unsetPreviewUsersMatchNoOne() {
    test:assertFalse(authorization:isPreviewUser("", "a@example.com"));
    test:assertFalse(authorization:isPreviewUser(" , ", ""));
    test:assertFalse(authorization:isPreviewUser("a@example.com", ""));
}
