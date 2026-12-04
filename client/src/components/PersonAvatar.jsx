import { Text, View } from "react-native";
import { theme } from "@/theme/theme";

const TONES = {
  primary: { bg: theme.primary, color: theme.onPrimary },
  danger: { bg: theme.danger, color: theme.onPrimary },
  inverse: { bg: theme.surface, color: theme.danger },
  invite: { bg: theme.surface, color: theme.primaryDark },
  muted: { bg: theme.border, color: theme.textMuted },
};

const STATUS_COLORS = { online: theme.success, offline: theme.placeholder };

function initialsOf(username = "") {
  const parts = username.split(/[_.\-\s]+/).filter(Boolean);
  const letters = parts.length > 1 ? parts[0][0] + parts[1][0] : username.slice(0, 2);
  return letters.toUpperCase();
}

export default function PersonAvatar({ username, size = 44, tone = "primary", status = null }) {
  const t = TONES[tone];
  const dot = Math.round(size * 0.27);

  return (
    <View
      accessibilityElementsHidden
      importantForAccessibility="no-hide-descendants"
      style={{
        width: size, height: size, borderRadius: size / 2, backgroundColor: t.bg,
        alignItems: "center", justifyContent: "center",
      }}
    >
      <Text style={{ fontFamily: theme.font.semibold, fontSize: Math.round(size * 0.34), color: t.color }}>
        {initialsOf(username)}
      </Text>
      {status && (
        <View style={{
          position: "absolute", right: -1, bottom: -1, width: dot, height: dot, borderRadius: dot / 2,
          backgroundColor: STATUS_COLORS[status], borderWidth: 2, borderColor: theme.surface,
        }} />
      )}
    </View>
  );
}
