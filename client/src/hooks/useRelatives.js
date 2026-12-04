import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useRouter } from "expo-router";
import { deviceKeys } from "@/hooks/useDevices";
import { useNotifications } from "@/hooks/useNotifications";
import { useRealtimeConnected } from "@/hooks/useRealtimeConnected";
import {
  acceptInvitation,
  declineInvitation,
  getInvitations,
  getLinkedUsers,
  getMyRelatives,
  getRelativeDevice,
  getRelativeDevices,
  getRelativeLatestMeasurement,
  getRelativeMeasurements,
  inviteRelative,
  removeRelative,
  unlinkUser,
} from "@/services/relatives";
import useAuthStore from "@/store/AuthStore";
import { roleFromToken } from "@/utils/jwt";

const LIVE_REFETCH_MS = 5000;
const INVITATIONS_REFETCH_MS = 60000;
const RELATIVE_TREND_LIMIT = 120;

export const relativeKeys = {
  all: ["relatives"],
  invitations: () => [...relativeKeys.all, "invitations"],
  mine: () => [...relativeKeys.all, "mine"],
  linkedUsers: () => [...relativeKeys.all, "linked-users"],
  devices: () => [...relativeKeys.all, "devices"],
};

// The role is in the access token; it becomes RELATIVE after the first accepted invitation.
export function useRole() {
  return useAuthStore((s) => roleFromToken(s.user?.accessToken));
}

// A token issued before the last link was removed still says RELATIVE; the server then answers 403.
async function emptyWhenForbidden(request) {
  try {
    return await request();
  } catch (error) {
    if (error.status === 403) return { content: [] };
    throw error;
  }
}

async function nullWhenNotFound(request) {
  try {
    return await request();
  } catch (error) {
    if (error.status === 404) return null;
    throw error;
  }
}

function usePollWhenOffline(live) {
  const connected = useRealtimeConnected();
  return live && !connected;
}

export function useInvitations() {
  const isLoggedIn = useAuthStore((s) => !!s.user);
  return useQuery({
    queryKey: relativeKeys.invitations(),
    queryFn: ({ signal }) => getInvitations({ signal }),
    select: (page) => page.content,
    enabled: isLoggedIn,
    // invitations arrive only by email, so the app checks for new ones itself
    refetchInterval: INVITATIONS_REFETCH_MS,
  });
}

// People I invited: PENDING and ACCEPTED together; id is the invited user's id.
export function useMyRelatives() {
  const isLoggedIn = useAuthStore((s) => !!s.user);
  return useQuery({
    queryKey: relativeKeys.mine(),
    queryFn: ({ signal }) => getMyRelatives({ signal }),
    select: (page) => page.content,
    enabled: isLoggedIn,
  });
}

export function useLinkedUsers() {
  const isRelative = useRole() === "RELATIVE";
  return useQuery({
    queryKey: relativeKeys.linkedUsers(),
    queryFn: ({ signal }) => emptyWhenForbidden(() => getLinkedUsers({ signal })),
    select: (page) => page.content,
    enabled: isRelative,
  });
}

export function useRelativeDevices({ live = false } = {}) {
  const isRelative = useRole() === "RELATIVE";
  const poll = usePollWhenOffline(live);
  return useQuery({
    queryKey: relativeKeys.devices(),
    queryFn: ({ signal }) => emptyWhenForbidden(() => getRelativeDevices({ signal })),
    select: (page) => page.content,
    enabled: isRelative,
    refetchInterval: poll ? LIVE_REFETCH_MS : false,
  });
}

// Linked users joined with their bracelets: [{ id, username, acceptedAt, devices: [Device] }].
export function useWatchedPeople({ live = false } = {}) {
  const isRelative = useRole() === "RELATIVE";
  const users = useLinkedUsers();
  const devices = useRelativeDevices({ live });

  const people = isRelative && users.data
    ? users.data.map((user) => ({
      id: user.id,
      username: user.username,
      acceptedAt: user.acceptedAt,
      devices: (devices.data ?? []).filter((owned) => owned.ownerId === user.id).map((owned) => owned.device),
    }))
    : [];

  return {
    people,
    isLoading: users.isLoading || devices.isLoading,
    error: users.error ?? devices.error,
    isFetching: users.isFetching || devices.isFetching,
    refetch: () => {
      users.refetch();
      devices.refetch();
    },
  };
}

// Latest unread fall notification per watched person (notifications come newest first): Map<userId, Notification>.
export function useWatchedFalls(people) {
  const { data: notifications } = useNotifications();
  const ownerOf = new Map(people.flatMap((person) => person.devices.map((device) => [device.deviceId, person.id])));
  const falls = new Map();

  (notifications ?? []).forEach((notification) => {
    if (notification.type !== "FALL_DETECTED" || notification.readAt) return;
    const userId = ownerOf.get(notification.deviceId);
    if (userId != null && !falls.has(userId)) falls.set(userId, notification);
  });

  return falls;
}

// Device queries share deviceKeys with the owner screens, so the STOMP events from useDeviceEvents update them too.
export function useRelativeDevice(userId, deviceId, { live = false, placeholder } = {}) {
  const poll = usePollWhenOffline(live);
  return useQuery({
    queryKey: deviceKeys.detail(deviceId),
    queryFn: ({ signal }) => getRelativeDevice(userId, deviceId, { signal }),
    enabled: !!userId && !!deviceId,
    placeholderData: placeholder,
    refetchInterval: poll ? LIVE_REFETCH_MS : false,
  });
}

export function useRelativeLatestMeasurement(userId, deviceId, { live = false } = {}) {
  const poll = usePollWhenOffline(live);
  return useQuery({
    queryKey: deviceKeys.latest(deviceId),
    queryFn: ({ signal }) => nullWhenNotFound(() => getRelativeLatestMeasurement(userId, deviceId, { signal })),
    enabled: !!userId && !!deviceId,
    refetchInterval: poll ? LIVE_REFETCH_MS : false,
  });
}

export function useRelativeMeasurements(userId, deviceId, { live = false } = {}) {
  const poll = usePollWhenOffline(live);
  return useQuery({
    queryKey: deviceKeys.measurements(deviceId, RELATIVE_TREND_LIMIT),
    queryFn: ({ signal }) => getRelativeMeasurements(userId, deviceId, { limit: RELATIVE_TREND_LIMIT, signal }),
    select: (page) => page.content,
    enabled: !!userId && !!deviceId,
    refetchInterval: poll ? LIVE_REFETCH_MS : false,
  });
}

// Relatives have no REST endpoint for AI analyses; the posture only arrives as a STOMP "analysis" event.
export function useLiveAnalysis(deviceId) {
  return useQuery({
    queryKey: deviceKeys.latestAnalysis(deviceId),
    queryFn: () => null,
    enabled: false,
  });
}

export function useInviteRelative() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: inviteRelative,
    onSuccess: () => queryClient.invalidateQueries({ queryKey: relativeKeys.mine() }),
  });
}

// Accepting changes the role, so the server sends new tokens; the old refresh token stops working.
export function useAcceptInvitation() {
  const queryClient = useQueryClient();
  const login = useAuthStore((s) => s.login);
  return useMutation({
    mutationFn: acceptInvitation,
    onSuccess: async (tokens) => {
      await login(tokens);
      await queryClient.invalidateQueries({ queryKey: relativeKeys.all });
    },
  });
}

export function useDeclineInvitation() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: declineInvitation,
    onSuccess: () => queryClient.invalidateQueries({ queryKey: relativeKeys.invitations() }),
  });
}

// Cancels a pending invitation or removes an accepted relative.
export function useRemoveRelative() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: removeRelative,
    onSuccess: () => queryClient.invalidateQueries({ queryKey: relativeKeys.mine() }),
  });
}

// Notifications only carry the deviceId, so a watched person's bracelet is found through the relative devices list.
export function useOpenDevice() {
  const router = useRouter();
  const queryClient = useQueryClient();
  const isRelative = useRole() === "RELATIVE";

  return async (deviceId) => {
    let owned = null;
    if (isRelative) {
      try {
        const page = await queryClient.fetchQuery({
          queryKey: relativeKeys.devices(),
          queryFn: ({ signal }) => emptyWhenForbidden(() => getRelativeDevices({ signal })),
          staleTime: 30000,
        });
        owned = page.content.find((item) => item.device.deviceId === deviceId);
      } catch {
        owned = null;
      }
    }

    if (owned) router.push({ pathname: "/family/[userId]", params: { userId: String(owned.ownerId), deviceId } });
    else router.push({ pathname: "/devices/[deviceId]", params: { deviceId } });
  };
}

export function useUnlinkUser() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: unlinkUser,
    onSuccess: () => queryClient.invalidateQueries({ queryKey: relativeKeys.all }),
  });
}
