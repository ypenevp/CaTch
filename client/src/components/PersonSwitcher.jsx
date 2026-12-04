import { ScrollView, Text, TouchableOpacity, View } from "react-native";
import { MaterialCommunityIcons } from "@expo/vector-icons";
import PersonAvatar from "@/components/PersonAvatar";
import { theme } from "@/theme/theme";

const ME = "me";

const chip = {
  height: 40, flexDirection: "row", alignItems: "center", gap: theme.space.sm,
  paddingLeft: theme.space.xs, paddingRight: 14, borderRadius: 20, borderWidth: 1,
};

function chipColors({ selected, alert }) {
  if (selected) return { borderColor: theme.primary, backgroundColor: theme.primarySoft, color: theme.primaryDark, tone: "primary" };
  if (alert) return { borderColor: theme.dangerBorder, backgroundColor: theme.dangerSoft, color: theme.danger, tone: "danger" };
  return { borderColor: theme.border, backgroundColor: theme.surface, color: theme.textMuted, tone: "muted" };
}

function Chip({ label, username, selected, alert, onPress }) {
  const c = chipColors({ selected, alert });

  return (
    <TouchableOpacity
      onPress={onPress}
      activeOpacity={0.8}
      accessibilityRole="tab"
      accessibilityLabel={alert ? `${label}, possible fall` : label}
      accessibilityState={{ selected }}
      style={{ ...chip, borderColor: c.borderColor, backgroundColor: c.backgroundColor, borderWidth: selected || alert ? 1.5 : 1 }}
    >
      <PersonAvatar username={username} size={32} tone={c.tone} />
      <Text style={{ fontFamily: selected || alert ? theme.font.semibold : theme.font.medium, fontSize: theme.size.sm, color: c.color }}>
        {label}
      </Text>
    </TouchableOpacity>
  );
}

export default function PersonSwitcher({ people = [], selectedId, onSelect, onSelectMe, onInvite }) {
  return (
    <View style={{
      flexDirection: "row", alignItems: "center", height: 60,
      backgroundColor: theme.surface, borderBottomWidth: 1, borderBottomColor: theme.border,
    }}>
      <ScrollView
        horizontal
        showsHorizontalScrollIndicator={false}
        accessibilityRole="tablist"
        accessibilityLabel="Whose bracelet"
        contentContainerStyle={{ alignItems: "center", gap: theme.space.sm, paddingLeft: theme.space.lg, paddingRight: theme.space.sm }}
      >
        <Chip label="Me" username="Me" selected={selectedId === ME} onPress={onSelectMe} />
        {people.map((person) => (
          <Chip
            key={person.id}
            label={person.username}
            username={person.username}
            selected={String(person.id) === String(selectedId)}
            alert={!!person.fall}
            onPress={() => onSelect(person.id)}
          />
        ))}
      </ScrollView>

      <View style={{
        alignSelf: "stretch", justifyContent: "center",
        paddingLeft: theme.space.md, paddingRight: theme.space.lg,
        borderLeftWidth: 1, borderLeftColor: theme.border,
      }}>
        <TouchableOpacity
          onPress={onInvite}
          activeOpacity={0.85}
          accessibilityRole="button"
          accessibilityLabel="Invite a relative"
          style={{
            width: 42, height: 42, borderRadius: 21, backgroundColor: theme.primary,
            alignItems: "center", justifyContent: "center", ...theme.shadow.fab,
          }}
        >
          <MaterialCommunityIcons name="plus" size={24} color={theme.onPrimary} />
        </TouchableOpacity>
      </View>
    </View>
  );
}
