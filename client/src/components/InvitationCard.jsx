import { ActivityIndicator, Text, TouchableOpacity, View } from "react-native";
import PersonAvatar from "@/components/PersonAvatar";
import { formatTimeAgo } from "@/utils/formatLastSeen";
import { theme } from "@/theme/theme";

export default function InvitationCard({ invitation, onAccept, onDecline, busy = false }) {
  const name = invitation.fromUsername;

  return (
    <View style={{
      flexDirection: "row", alignItems: "center", gap: theme.space.md,
      backgroundColor: theme.primarySoft, borderRadius: theme.radius,
      borderWidth: 1, borderColor: theme.primaryBorder,
      paddingVertical: theme.space.md, paddingLeft: theme.space.md, paddingRight: theme.space.sm,
    }}>
      <PersonAvatar username={name} size={40} tone="invite" />

      <View style={{ flex: 1 }}>
        <Text numberOfLines={2} style={{ fontFamily: theme.font.regular, fontSize: theme.size.sm, color: theme.text }}>
          <Text style={{ fontFamily: theme.font.semibold }}>{name}</Text> invited you
        </Text>
        <Text style={{ fontFamily: theme.font.regular, fontSize: theme.size.xs, color: theme.textMuted, marginTop: 2 }}>
          {formatTimeAgo(invitation.invitedAt)}
        </Text>
      </View>

      {busy ? (
        <ActivityIndicator color={theme.primary} style={{ paddingHorizontal: theme.space.lg }} />
      ) : (
        <>
          <TouchableOpacity
            onPress={onDecline}
            activeOpacity={0.7}
            hitSlop={6}
            accessibilityRole="button"
            accessibilityLabel={`Decline invitation from ${name}`}
            style={{ height: 40, paddingHorizontal: theme.space.sm, justifyContent: "center" }}
          >
            <Text style={{ fontFamily: theme.font.medium, fontSize: theme.size.sm, color: theme.primaryDark }}>Decline</Text>
          </TouchableOpacity>
          <TouchableOpacity
            onPress={onAccept}
            activeOpacity={0.85}
            accessibilityRole="button"
            accessibilityLabel={`Accept invitation from ${name}`}
            style={{
              height: 40, paddingHorizontal: 14, borderRadius: 10,
              backgroundColor: theme.primary, justifyContent: "center",
            }}
          >
            <Text style={{ fontFamily: theme.font.semibold, fontSize: theme.size.sm, color: theme.onPrimary }}>Accept</Text>
          </TouchableOpacity>
        </>
      )}
    </View>
  );
}
