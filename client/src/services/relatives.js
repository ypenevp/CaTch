import { api } from "@/services/apiClient";

const BASE = "/api/v1/relatives";
const PAGE = "page=0&size=50";
const enc = encodeURIComponent;

// Inviting side: people who can see my bracelets.
export const inviteRelative = (username) => api.post(`${BASE}/invitations`, { username });

export const getMyRelatives = ({ signal } = {}) => api.get(`${BASE}?${PAGE}`, { signal });

export const removeRelative = (relativeId) => api.delete(`${BASE}/${enc(relativeId)}`);

// Invited side: invitations sent to me.
export const getInvitations = ({ signal } = {}) => api.get(`${BASE}/invitations?${PAGE}`, { signal });

export const acceptInvitation = (invitationId) => api.post(`${BASE}/invitations/${enc(invitationId)}/accept`);

export const declineInvitation = (invitationId) => api.post(`${BASE}/invitations/${enc(invitationId)}/decline`);

// Relative side (role RELATIVE): people whose bracelets I can see.
export const getLinkedUsers = ({ signal } = {}) => api.get(`${BASE}/users?${PAGE}`, { signal });

export const unlinkUser = (userId) => api.delete(`${BASE}/users/${enc(userId)}`);

export const getRelativeDevices = ({ signal } = {}) => api.get(`${BASE}/devices?${PAGE}`, { signal });

export const getRelativeDevice = (userId, deviceId, { signal } = {}) =>
  api.get(`${BASE}/users/${enc(userId)}/devices/${enc(deviceId)}`, { signal });

export const getRelativeLatestMeasurement = (userId, deviceId, { signal } = {}) =>
  api.get(`${BASE}/users/${enc(userId)}/devices/${enc(deviceId)}/measurements/latest`, { signal });

export const getRelativeMeasurements = (userId, deviceId, { limit, signal } = {}) =>
  api.get(`${BASE}/users/${enc(userId)}/devices/${enc(deviceId)}/measurements?limit=${limit}`, { signal });
