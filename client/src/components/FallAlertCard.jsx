import { ActivityIndicator, Text, TouchableOpacity, View } from "react-native";
import { Ionicons } from "@expo/vector-icons";
import PersonAvatar from "@/components/PersonAvatar";
import { formatHourMinute } from "@/utils/formatClockTime";
import { theme } from "@/theme/theme";

const action = {
  flex: 1, height: 46, borderRadius: 12, alignItems: "center", justifyContent: "center",
};

// fall is a FALL_DETECTED notification: { id, deviceId, detectedAt, fallProbability }
export default function FallAlertCard({ username, fall, onOpen, onSeen, seeing = false }) {
  const details = [formatHourMinute(fall.detectedAt), fall.deviceId];
  if (fall.fallProbability != null) details.push(`${Math.round(fall.fallProbability * 100)}% probability`);

  return (
    <View
      accessibilityRole="alert"
      style={{
        backgroundColor: theme.danger, borderRadius: theme.radius + 2,
        padding: theme.space.lg, gap: 14, ...theme.shadow.alert,
      }}
    >
      <View style={{ flexDirection: "row", alignItems: "center", gap: theme.space.md }}>
        <PersonAvatar username={username} size={48} tone="inverse" />
        <View style={{ flex: 1 }}>
          <Text style={{ fontFamily: theme.font.semibold, fontSize: theme.size.lg, color: theme.onPrimary }}>
            {username} may have fallen
          </Text>
          <Text style={{ fontFamily: theme.font.regular, fontSize: theme.size.sm, color: theme.dangerBorder, marginTop: 2 }}>
            {details.join(" · ")}
          </Text>
        </View>
        <Ionicons name="warning-outline" size={24} color={theme.onPrimary} />
      </View>

      <View style={{ flexDirection: "row", gap: theme.space.sm }}>
        <TouchableOpacity
          onPress={onOpen}
          activeOpacity={0.85}
          accessibilityRole="button"
          accessibilityLabel={`Open ${username}'s bracelet`}
          style={{ ...action, backgroundColor: theme.surface }}
        >
          <Text style={{ fontFamily: theme.font.semibold, fontSize: theme.size.md, color: theme.danger }}>Open bracelet</Text>
        </TouchableOpacity>
        <TouchableOpacity
          onPress={onSeen}
          disabled={seeing}
          activeOpacity={0.7}
          accessibilityRole="button"
          accessibilityState={{ busy: seeing, disabled: seeing }}
          style={{ ...action, borderWidth: 1.5, borderColor: theme.onDangerOutline }}
        >
          {seeing ? (
            <ActivityIndicator color={theme.onPrimary} />
          ) : (
            <Text style={{ fontFamily: theme.font.medium, fontSize: theme.size.md, color: theme.onPrimary }}>Mark as seen</Text>
          )}
        </TouchableOpacity>
      </View>
    </View>
  );
}
