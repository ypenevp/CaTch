import { useState } from "react";
import { ActivityIndicator, Alert, ScrollView, Text, TouchableOpacity, View } from "react-native";
import { Redirect, useIsFocused, useLocalSearchParams, useRouter } from "expo-router";
import Banner from "@/components/Banner";
import ErrorBox from "@/components/ErrorBox";
import InviteRelativeSheet from "@/components/InviteRelativeSheet";
import PersonAvatar from "@/components/PersonAvatar";
import PersonSwitcher from "@/components/PersonSwitcher";
import PostureFigure, { POSTURE_LABELS } from "@/components/PostureFigure";
import RetryBox from "@/components/RetryBox";
import VitalRing from "@/components/VitalRing";
import VitalsTrend from "@/components/VitalsTrend";
import { useDeviceEvents } from "@/hooks/useDeviceEvents";
import { useDevices } from "@/hooks/useDevices";
import {
  useLiveAnalysis,
  useRelativeDevice,
  useRelativeLatestMeasurement,
  useRelativeMeasurements,
  useUnlinkUser,
  useWatchedFalls,
  useWatchedPeople,
} from "@/hooks/useRelatives";
import useAuthStore from "@/store/AuthStore";
import { formatHourMinute } from "@/utils/formatClockTime";
import { formatLastSeen } from "@/utils/formatLastSeen";
import { postureFromAnalysis } from "@/utils/postureFromAnalysis";
import { theme } from "@/theme/theme";

const VITALS_W = 104;
const HR_SCALE = [40, 160];
const SPO2_SCALE = [85, 100];
const DEFAULT_POSTURE = "sitting";

const card = {
  backgroundColor: theme.surface, borderRadius: theme.radius,
  borderWidth: 1, borderColor: theme.border, ...theme.shadow.card,
};

const sectionTitle = {
  fontFamily: theme.font.semibold, fontSize: theme.size.lg, color: theme.text,
  marginTop: theme.space.xl, marginBottom: theme.space.md,
};
const caption = { fontFamily: theme.font.regular, fontSize: theme.size.xs, color: theme.textMuted, marginTop: -theme.space.sm };
const muted = { fontFamily: theme.font.regular, fontSize: theme.size.sm, color: theme.textMuted };

function rangeOf(measurements, key) {
  const values = measurements.map((m) => m[key]).filter((v) => v != null);
  return values.length ? { lo: Math.min(...values), hi: Math.max(...values) } : null;
}

function postureText(posture, online) {
  if (!posture) return online ? "Waiting for activity…" : "No activity yet";
  return online ? POSTURE_LABELS[posture] : `Last known: ${POSTURE_LABELS[posture]}`;
}

function LatestReading({ latest, analysis, measurements, online, active }) {
  const [cardWidth, setCardWidth] = useState(0);
  const posture = postureFromAnalysis(analysis);
  const fallen = posture === "fallen" && online;
  const figureWidth = cardWidth - theme.space.lg * 2 - theme.space.md - VITALS_W;
  const heartRate = latest?.heartRate ?? null;
  const spo2 = latest?.spo2 ?? null;

  return (
    <View
      onLayout={(e) => setCardWidth(e.nativeEvent.layout.width)}
      style={{ ...card, flexDirection: "row", alignItems: "center", padding: theme.space.lg, gap: theme.space.md }}
    >
      <View style={{ flex: 1, alignItems: "center" }}>
        {cardWidth > 0 && (
          <PostureFigure posture={posture ?? DEFAULT_POSTURE} bpm={heartRate} online={online && !!posture} active={active} width={figureWidth} />
        )}
        <Text style={{
          fontFamily: theme.font.semibold, fontSize: theme.size.lg, marginTop: theme.space.sm, textAlign: "center",
          color: fallen ? theme.danger : online && posture ? theme.text : theme.textMuted,
        }}>
          {postureText(posture, online)}
        </Text>
      </View>

      <View style={{ width: VITALS_W, alignItems: "center", gap: theme.space.sm }}>
        <View style={{ alignItems: "center" }}>
          <VitalRing
            value={heartRate} min={HR_SCALE[0]} max={HR_SCALE[1]} range={rangeOf(measurements, "heartRate")}
            label="bpm" name="Heart rate" unit="bpm" metric={theme.metric.heart}
            online={online} active={active} pulseBpm={heartRate} size={VITALS_W}
          />
          <Text style={caption}>Heart rate</Text>
        </View>
        <View style={{ alignItems: "center" }}>
          <VitalRing
            value={spo2} min={SPO2_SCALE[0]} max={SPO2_SCALE[1]} range={rangeOf(measurements, "spo2")}
            label="%" name="Blood oxygen" unit="percent" metric={theme.metric.oxygen}
            online={online} active={active} size={VITALS_W}
          />
          <Text style={caption}>Blood oxygen</Text>
        </View>
        {!latest && <Text style={{ ...muted, fontSize: theme.size.xs }}>No data yet</Text>}
      </View>
    </View>
  );
}

function Bracelet({ person, first, live }) {
  const deviceId = first.deviceId;
  useDeviceEvents([deviceId], { enabled: live });
  const device = useRelativeDevice(person.id, deviceId, { live, placeholder: first });
  const latest = useRelativeLatestMeasurement(person.id, deviceId, { live });
  const history = useRelativeMeasurements(person.id, deviceId, { live });
  const { data: analysis } = useLiveAnalysis(deviceId);
  const online = !!device.data?.online;

  return (
    <>
      <Text accessibilityRole="header" style={sectionTitle}>Latest reading</Text>
      {latest.error ? (
        <RetryBox message={latest.error.message} onRetry={() => latest.refetch()} busy={latest.isFetching} />
      ) : latest.isLoading ? (
        <ActivityIndicator color={theme.primary} />
      ) : (
        <LatestReading latest={latest.data} analysis={analysis} measurements={history.data ?? []} online={online} active={live} />
      )}

      <Text accessibilityRole="header" style={sectionTitle}>Last 2 minutes</Text>
      <VitalsTrend
        measurements={history.data ?? []}
        loading={history.isLoading}
        error={history.error}
        onRetry={() => history.refetch()}
        retrying={history.isFetching}
      />
      <Text style={{ ...muted, marginTop: theme.space.sm }}>
        Longer history is only visible to {person.username}.
      </Text>
    </>
  );
}

function DevicePicker({ devices, selectedId, onSelect }) {
  return (
    <View accessibilityRole="tablist" style={{ flexDirection: "row", flexWrap: "wrap", gap: theme.space.sm, marginTop: theme.space.lg }}>
      {devices.map((device) => {
        const selected = device.deviceId === selectedId;
        return (
          <TouchableOpacity
            key={device.deviceId}
            onPress={() => onSelect(device.deviceId)}
            activeOpacity={0.8}
            accessibilityRole="tab"
            accessibilityState={{ selected }}
            style={{
              height: 36, paddingHorizontal: 14, borderRadius: 18, justifyContent: "center", borderWidth: 1,
              borderColor: selected ? theme.primary : theme.border,
              backgroundColor: selected ? theme.primarySoft : theme.surface,
            }}
          >
            <Text style={{ fontFamily: selected ? theme.font.semibold : theme.font.medium, fontSize: theme.size.sm, color: selected ? theme.primaryDark : theme.textMuted }}>
              {device.deviceId}
            </Text>
          </TouchableOpacity>
        );
      })}
    </View>
  );
}

function PersonDetails({ person, deviceId, fall, live, onSelectDevice, onStopped }) {
  const unlink = useUnlinkUser();
  const first = person.devices.find((d) => d.deviceId === deviceId) ?? person.devices[0];
  const { data: device = first } = useRelativeDevice(person.id, first?.deviceId, { live, placeholder: first });
  const online = !!device?.online;

  const confirmStop = () => Alert.alert(
    `Stop watching ${person.username}?`,
    "You will no longer see their bracelet or get their fall alerts. They can invite you again.",
    [
      { text: "Cancel", style: "cancel" },
      { text: "Stop watching", style: "destructive", onPress: () => unlink.mutate(person.id, { onSuccess: onStopped }) },
    ],
  );

  return (
    <>
      <View style={{ flexDirection: "row", alignItems: "center", gap: theme.space.md }}>
        <PersonAvatar username={person.username} size={48} tone={fall ? "danger" : online ? "primary" : "muted"} />
        <View style={{ flex: 1 }}>
          <Text accessibilityRole="header" numberOfLines={1} style={{ fontFamily: theme.font.semibold, fontSize: theme.size.xl, color: theme.text }}>
            {person.username}
          </Text>
          <Text style={{ ...muted, marginTop: 2 }}>
            {device ? (
              <>
                <Text style={{ fontFamily: theme.font.medium, color: online ? theme.successText : theme.textMuted }}>
                  {online ? "Online" : formatLastSeen(device.lastSeen)}
                </Text>
                {" · "}{device.deviceId}
              </>
            ) : "No bracelet yet"}
          </Text>
        </View>
      </View>

      {person.devices.length > 1 && (
        <DevicePicker devices={person.devices} selectedId={first.deviceId} onSelect={onSelectDevice} />
      )}

      {fall && (
        <View style={{ marginTop: theme.space.lg, marginBottom: -theme.space.lg }}>
          <Banner variant="error" message={`Possible fall at ${formatHourMinute(fall.detectedAt)} on ${fall.deviceId}. Check on them now.`} />
        </View>
      )}

      {first ? (
        <Bracelet key={first.deviceId} person={person} first={first} live={live} />
      ) : (
        <Text style={{ ...muted, marginTop: theme.space.xl }}>
          {person.username} has not added a bracelet yet. It will show up here when they do.
        </Text>
      )}

      <View style={{ marginTop: theme.space.xxl }}>
        <ErrorBox message={unlink.error?.message} />
        <TouchableOpacity
          onPress={confirmStop}
          disabled={unlink.isPending}
          activeOpacity={0.7}
          hitSlop={8}
          accessibilityRole="button"
          accessibilityState={{ busy: unlink.isPending, disabled: unlink.isPending }}
          style={{ alignSelf: "center", paddingVertical: theme.space.sm }}
        >
          <Text style={{ fontFamily: theme.font.medium, fontSize: theme.size.sm, color: theme.danger }}>
            {unlink.isPending ? "Stopping…" : "Stop watching"}
          </Text>
        </TouchableOpacity>
      </View>
    </>
  );
}

export default function FamilyMember() {
  const router = useRouter();
  const { userId, deviceId } = useLocalSearchParams();
  const isLoggedIn = useAuthStore((s) => !!s.user);
  const live = useIsFocused();
  const [inviteOpen, setInviteOpen] = useState(false);
  const watched = useWatchedPeople({ live });
  const falls = useWatchedFalls(watched.people);
  const { data: myDevices } = useDevices();

  if (!isLoggedIn) return <Redirect href="/" />;

  const person = watched.people.find((p) => String(p.id) === String(userId));
  const switcherPeople = watched.people.map((p) => ({ ...p, fall: falls.get(p.id) }));

  const openMe = () => {
    const mine = myDevices?.[0];
    if (mine) router.replace({ pathname: "/devices/[deviceId]", params: { deviceId: mine.deviceId } });
    else router.replace("/");
  };

  return (
    <View style={{ flex: 1, backgroundColor: theme.bg }}>
      <PersonSwitcher
        people={switcherPeople}
        selectedId={userId}
        onSelect={(id) => router.setParams({ userId: String(id), deviceId: undefined })}
        onSelectMe={openMe}
        onInvite={() => setInviteOpen(true)}
      />

      <ScrollView contentContainerStyle={{ padding: theme.space.lg, paddingBottom: theme.space.xl }}>
        {watched.isLoading ? (
          <ActivityIndicator color={theme.primary} style={{ marginTop: theme.space.xl }} />
        ) : watched.error ? (
          <RetryBox message={watched.error.message} onRetry={watched.refetch} busy={watched.isFetching} />
        ) : !person ? (
          <Text style={{ ...muted, textAlign: "center", marginTop: theme.space.xl }}>
            You can no longer see this person's bracelet.
          </Text>
        ) : (
          <PersonDetails
            key={person.id}
            person={person}
            deviceId={deviceId}
            fall={falls.get(person.id)}
            live={live}
            onSelectDevice={(id) => router.setParams({ deviceId: id })}
            onStopped={() => router.replace("/")}
          />
        )}
      </ScrollView>

      <InviteRelativeSheet visible={inviteOpen} onClose={() => setInviteOpen(false)} />
    </View>
  );
}
