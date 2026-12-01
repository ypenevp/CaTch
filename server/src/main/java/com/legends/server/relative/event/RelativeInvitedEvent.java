package com.legends.server.relative.event;

public record RelativeInvitedEvent(
        Long invitationId,
        String relativeEmail,
        String relativeUsername,
        String inviterUsername
) {
}
