import { useState } from "react";
import { ActivityIndicator, Alert, FlatList, Text, TouchableOpacity, View } from "react-native";
import { Ionicons } from "@expo/vector-icons";
import { Redirect, useRouter } from "expo-router";
import ErrorBox from "@/components/ErrorBox";
import InviteRelativeSheet from "@/components/InviteRelativeSheet";
import PersonAvatar from "@/components/PersonAvatar";
import PrimaryButton from "@/components/PrimaryButton";
import RetryBox from "@/components/RetryBox";
import { useMyRelatives, useRemoveRelative } from "@/hooks/useRelatives";
import useAuthStore from "@/store/AuthStore";
import { formatShortDate } from "@/utils/formatClockTime";
import { formatTimeAgo } from "@/utils/formatLastSeen";
import { theme } from "@/theme/theme";

const muted = { fontFamily: theme.font.regular, fontSize: theme.size.sm, color: theme.textMuted };

function RelativeRow({ relative, busy, onRemove }) {
  const pending = relative.status === "PENDING";
  const detail = pending ? `Invitation sent ${formatTimeAgo(relative.invitedAt)}` : `Since ${formatShortDate(relative.acceptedAt)}`;
  const action = pending ? "Cancel" : "Remove";

  return (
    <View style={{
      flexDirection: "row", alignItems: "center", gap: theme.space.md,
      backgroundColor: theme.surface, borderRadius: theme.radius,
      borderWidth: 1, borderColor: theme.border, padding: 14,
    }}>
      <PersonAvatar username={relative.username} size={40} tone={pending ? "muted" : "primary"} />
      <View style={{ flex: 1 }}>
        <Text numberOfLines={1} style={{ fontFamily: theme.font.semibold, fontSize: theme.size.md, color: theme.text }}>
          {relative.username}
        </Text>
        <Text style={{ ...muted, color: pending ? theme.primaryDark : theme.textMuted, marginTop: 2 }}>{detail}</Text>
      </View>
      {busy ? (
        <ActivityIndicator color={theme.primary} style={{ paddingHorizontal: theme.space.lg }} />
      ) : (
        <TouchableOpacity
          onPress={onRemove}
          activeOpacity={0.7}
          accessibilityRole="button"
          accessibilityLabel={`${action} ${relative.username}`}
          style={{
            height: 36, paddingHorizontal: theme.space.md, borderRadius: 10, justifyContent: "center",
            borderWidth: 1, borderColor: pending ? theme.border : theme.dangerBorder,
          }}
        >
          <Text style={{ fontFamily: theme.font.medium, fontSize: theme.size.sm, color: pending ? theme.textMuted : theme.danger }}>
            {action}
          </Text>
        </TouchableOpacity>
      )}
    </View>
  );
}

export default function Viewers() {
  const router = useRouter();
  const isLoggedIn = useAuthStore((s) => !!s.user);
  const [inviteOpen, setInviteOpen] = useState(false);
  const relatives = useMyRelatives();
  const remove = useRemoveRelative();

  if (!isLoggedIn) return <Redirect href="/" />;

  const goBack = () => (router.canGoBack() ? router.back() : router.replace("/"));

  const confirmRemove = (relative) => {
    if (relative.status === "PENDING") {
      remove.mutate(relative.id);
      return;
    }
    Alert.alert(
      `Remove ${relative.username}?`,
      "They will stop seeing your bracelet and stop getting your fall alerts.",
      [
        { text: "Cancel", style: "cancel" },
        { text: "Remove", style: "destructive", onPress: () => remove.mutate(relative.id) },
      ],
    );
  };

  return (
    <View style={{ flex: 1, backgroundColor: theme.bg }}>
      <FlatList
        data={relatives.data ?? []}
        keyExtractor={(relative) => String(relative.id)}
        renderItem={({ item }) => (
          <RelativeRow
            relative={item}
            busy={remove.isPending && remove.variables === item.id}
            onRemove={() => confirmRemove(item)}
          />
        )}
        contentContainerStyle={{ padding: theme.space.lg, paddingBottom: theme.space.xl, gap: theme.space.md }}
        ListHeaderComponent={
          <View style={{ gap: theme.space.md }}>
            <View style={{ flexDirection: "row", alignItems: "center", gap: theme.space.md }}>
              <TouchableOpacity
                onPress={goBack}
                activeOpacity={0.7}
                accessibilityRole="button"
                accessibilityLabel="Go back"
                style={{
                  width: 44, height: 44, borderRadius: theme.radius,
                  backgroundColor: theme.surface, borderWidth: 1, borderColor: theme.border,
                  alignItems: "center", justifyContent: "center",
                }}
              >
                <Ionicons name="arrow-back" size={22} color={theme.text} />
              </TouchableOpacity>
              <Text accessibilityRole="header" style={{ fontFamily: theme.font.semibold, fontSize: theme.size.xl, color: theme.text }}>
                Who can see you
              </Text>
            </View>
            <Text style={muted}>
              These people see your bracelets live and get your fall alerts. Pending invitations wait for them to accept.
            </Text>
            <ErrorBox message={remove.error?.message} />
          </View>
        }
        ListEmptyComponent={
          relatives.isLoading ? (
            <ActivityIndicator color={theme.primary} style={{ marginTop: theme.space.xl }} />
          ) : relatives.error ? (
            <RetryBox message={relatives.error.message} onRetry={() => relatives.refetch()} busy={relatives.isFetching} />
          ) : (
            <Text style={{ ...muted, textAlign: "center", marginTop: theme.space.lg }}>No one can see your bracelet yet.</Text>
          )
        }
        ListFooterComponent={
          <PrimaryButton title="Invite a relative" icon="person-add-outline" onPress={() => setInviteOpen(true)} style={{ marginTop: theme.space.md }} />
        }
      />

      <InviteRelativeSheet visible={inviteOpen} onClose={() => setInviteOpen(false)} />
    </View>
  );
}
