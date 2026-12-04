import { Text, TouchableOpacity, View } from "react-native";
import { MaterialCommunityIcons } from "@expo/vector-icons";
import PersonAvatar from "@/components/PersonAvatar";
import { POSTURE_LABELS } from "@/components/PostureFigure";
import { useLiveAnalysis, useRelativeDevice, useRelativeLatestMeasurement } from "@/hooks/useRelatives";
import { formatLastSeen } from "@/utils/formatLastSeen";
import { postureFromAnalysis } from "@/utils/postureFromAnalysis";
import { theme } from "@/theme/theme";

const muted = { fontFamily: theme.font.regular, fontSize: theme.size.sm, color: theme.textMuted };

function Vital({ icon, color, text }) {
  return (
    <View style={{ flexDirection: "row", alignItems: "center", gap: theme.space.xs }}>
      <MaterialCommunityIcons name={icon} size={16} color={color} />
      <Text style={{ fontFamily: theme.font.medium, fontSize: theme.size.sm, color: theme.text }}>{text}</Text>
    </View>
  );
}

function statusText({ device, latest, posture }) {
  if (!device) return "No bracelet yet";
  if (!device.online) return formatLastSeen(device.lastSeen);
  const parts = [];
  if (latest?.heartRate != null) parts.push(`${latest.heartRate} bpm`);
  if (latest?.spo2 != null) parts.push(`${latest.spo2}% oxygen`);
  if (posture) parts.push(POSTURE_LABELS[posture]);
  return parts.length ? parts.join(", ") : "Online";
}

export default function PersonCard({ person, live = false, onPress }) {
  const first = person.devices[0];
  const deviceId = first?.deviceId;
  const { data: device = first } = useRelativeDevice(person.id, deviceId, { live, placeholder: first });
  const { data: latest } = useRelativeLatestMeasurement(person.id, deviceId, { live });
  const { data: analysis } = useLiveAnalysis(deviceId);

  const online = !!device?.online;
  const posture = online ? postureFromAnalysis(analysis) : null;
  const status = statusText({ device, latest, posture });

  return (
    <TouchableOpacity
      onPress={onPress}
      activeOpacity={0.8}
      accessibilityRole="button"
      accessibilityLabel={`${person.username}, ${status}`}
      style={{
        flexDirection: "row", alignItems: "center", gap: theme.space.md,
        backgroundColor: theme.surface, borderRadius: theme.radius,
        borderWidth: 1, borderColor: theme.border, padding: 14, ...theme.shadow.card,
      }}
    >
      <PersonAvatar username={person.username} tone={online ? "primary" : "muted"} status={device ? (online ? "online" : "offline") : null} />

      <View style={{ flex: 1, gap: 5 }}>
        <Text numberOfLines={1} style={{ fontFamily: theme.font.semibold, fontSize: theme.size.md, color: theme.text }}>
          {person.username}
        </Text>
        {online && latest ? (
          <View style={{ flexDirection: "row", alignItems: "center", flexWrap: "wrap", columnGap: theme.space.md, rowGap: theme.space.xs }}>
            {latest.heartRate != null && <Vital icon="heart-outline" color={theme.metric.heart.color} text={`${latest.heartRate} bpm`} />}
            {latest.spo2 != null && <Vital icon="water-outline" color={theme.metric.oxygen.color} text={`${latest.spo2}%`} />}
            {posture && <Text style={muted}>{POSTURE_LABELS[posture]}</Text>}
          </View>
        ) : (
          <Text style={muted}>{status}</Text>
        )}
      </View>

      <MaterialCommunityIcons name="chevron-right" size={22} color={theme.placeholder} />
    </TouchableOpacity>
  );
}
