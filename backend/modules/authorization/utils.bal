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

import ballerina/http;
import ballerina/log;
import pitstop.constants;

# Check permissions.
#
# + requiredRoles - Required Role list
# + userRoles - Roles list, the user has
# + return - Allow or not
public isolated function hasPermission(string[] requiredRoles, string[] userRoles) returns boolean {
    if userRoles.length() == 0 && requiredRoles.length() > 0 {
        return false;
    }

    final string[] & readonly userRolesReadOnly = userRoles.cloneReadOnly();
    return requiredRoles.every(role => userRolesReadOnly.indexOf(role) !is ());
}

# Split a comma separated config value into trimmed, non-empty items.
#
# + value - Comma separated value, for example "a, b,,c"
# + return - The items, empty when the value is empty or blank
isolated function splitList(string value) returns string[] {
    string[] items = [];
    foreach string item in re `,`.split(value) {
        string trimmed = item.trim();
        if trimmed != "" {
            items.push(trimmed);
        }
    }
    return items;
}

# Check whether the user is a member of any of the given sales preview roles.
# Only an explicit membership counts, admins do not get preview access implicitly.
# An unset (empty or blank) preview role list never matches anyone.
#
# + previewRoles - The configured preview role names, comma separated
# + userRoles - Groups of the user
# + return - True if at least one preview role is set and the user belongs to one of them
public isolated function isPreviewRoleMember(string previewRoles, string[] userRoles) returns boolean {
    foreach string role in splitList(previewRoles) {
        if hasPermission([role], userRoles) {
            return true;
        }
    }
    return false;
}

# Check whether the email is in the given list of preview users. Emails are compared ignoring case.
# An unset (empty or blank) list never matches anyone.
#
# + previewUsers - The configured preview user emails, comma separated
# + userEmail - Email of the user
# + return - True if the email is in the list
public isolated function isPreviewUser(string previewUsers, string userEmail) returns boolean {
    string email = userEmail.trim().toLowerAscii();
    if email == "" {
        return false;
    }
    foreach string item in splitList(previewUsers) {
        if item.toLowerAscii() == email {
            return true;
        }
    }
    return false;
}

# Check whether the user gets the sales preview privilege, either through membership of a configured
# preview role or because their email is in the configured preview users list.
#
# + userRoles - Groups of the user
# + userEmail - Email of the user
# + return - True if the user is a preview role member or a listed preview user
public isolated function hasPreviewAccess(string[] userRoles, string userEmail) returns boolean {
    return isPreviewRoleMember(authorizedRoles.previewRole, userRoles) || isPreviewUser(previewUsers, userEmail);
}

# Check if the requesting user has admin access.
#
# + ctx - Request context
# + return - () if user is authorized, or http:Forbidden/http:InternalServerError on failure
public isolated function checkAdminAccess(http:RequestContext ctx) returns http:Forbidden|http:InternalServerError? {
    string[]|error userGroups = ctx.getWithType(REQUESTED_BY_USER_ROLES);
    if userGroups is error {
        log:printError(constants:GET_USER_ROLE_ERROR, userGroups);
        return <http:InternalServerError> { body: constants:GET_USER_ROLE_ERROR };
    }

    if !hasPermission([authorizedRoles.adminRole], userGroups) {
        log:printError(constants:UNAUTHORIZED_ACCESS_ERROR);
        return http:FORBIDDEN;
    }

    return ();
}

# Whether the requesting user is a Sales Admin.
#
# + ctx - Request context
# + return - True for a Sales Admin, false for anyone else, or an error if the caller's groups can't be read
public isolated function isSalesAdmin(http:RequestContext ctx) returns boolean|error {
    string[] userGroups = check ctx.getWithType(REQUESTED_BY_USER_ROLES);
    return hasPermission([authorizedRoles.adminRole], userGroups);
}

# Check if the requesting user can view the analytics dashboard (admins and analytics viewers).
#
# + ctx - Request context
# + return - () if user is authorized, or http:Forbidden/http:InternalServerError on failure
public isolated function checkAnalyticsAccess(http:RequestContext ctx) returns http:Forbidden|http:InternalServerError? {
    string[]|error userGroups = ctx.getWithType(REQUESTED_BY_USER_ROLES);
    if userGroups is error {
        log:printError(constants:GET_USER_ROLE_ERROR, userGroups);
        return <http:InternalServerError> { body: constants:GET_USER_ROLE_ERROR };
    }

    if !hasPermission([authorizedRoles.adminRole], userGroups) && !hasPermission([authorizedRoles.analyticsViewerRole], userGroups) {
        log:printError(constants:UNAUTHORIZED_ACCESS_ERROR);
        return http:FORBIDDEN;
    }

    return ();
}

# Converts a single string or an array of strings into a single consolidated string.
#
# + value - The dynamic claim value from the JWT
# + return - Consolidate string layout
isolated function stringifyClaim(string|string[]? value) returns string {
    if value is () {
        return "";
    }
    if value is string[] {
        // If it's an array, join elements with commas: "Sales Team, Customer Success Team"
        return ", ".join(...value);
    }
    return value;
}
