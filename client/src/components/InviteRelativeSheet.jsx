import { useState } from "react";
import { KeyboardAvoidingView, Modal, Platform, Pressable, Text, TouchableOpacity, View } from "react-native";
import { Ionicons } from "@expo/vector-icons";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import AuthInput from "@/components/AuthInput";
import Banner from "@/components/Banner";
import ErrorBox from "@/components/ErrorBox";
import PrimaryButton from "@/components/PrimaryButton";
import { useInviteRelative } from "@/hooks/useRelatives";
import { theme } from "@/theme/theme";

export default function InviteRelativeSheet({ visible, onClose }) {
  const insets = useSafeAreaInsets();
  const invite = useInviteRelative();
  const [username, setUsername] = useState("");
  const [fieldError, setFieldError] = useState(null);
  const [sentTo, setSentTo] = useState(null);

  const close = () => {
    setUsername("");
    setFieldError(null);
    setSentTo(null);
    invite.reset();
    onClose();
  };

  const onSubmit = () => {
    const trimmed = username.trim();
    if (!trimmed) {
      setFieldError("Enter a username.");
      return;
    }
    setFieldError(null);
    setSentTo(null);
    invite.mutate(trimmed, {
      onSuccess: (relative) => {
        setSentTo(relative.username);
        setUsername("");
      },
    });
  };

  return (
    <Modal visible={visible} transparent statusBarTranslucent animationType="slide" onRequestClose={close}>
      <KeyboardAvoidingView style={{ flex: 1 }} behavior={Platform.OS === "ios" ? "padding" : "height"}>
        <Pressable
          onPress={close}
          accessibilityRole="button"
          accessibilityLabel="Close"
          style={{ flex: 1, backgroundColor: theme.overlay }}
        />
        <View
          accessibilityViewIsModal
          style={{
            backgroundColor: theme.surface,
            borderTopLeftRadius: 22, borderTopRightRadius: 22,
            paddingHorizontal: theme.space.xl, paddingTop: 10,
            paddingBottom: insets.bottom + theme.space.xl,
          }}
        >
          <View style={{ alignSelf: "center", width: 40, height: 4, borderRadius: 2, backgroundColor: theme.handle }} />

          <View style={{ flexDirection: "row", alignItems: "center", justifyContent: "space-between", marginTop: theme.space.md }}>
            <Text accessibilityRole="header" style={{ fontFamily: theme.font.semibold, fontSize: theme.size.xl, color: theme.text }}>
              Invite a relative
            </Text>
            <TouchableOpacity
              onPress={close}
              hitSlop={10}
              accessibilityRole="button"
              accessibilityLabel="Close"
              style={{ width: 44, height: 44, alignItems: "center", justifyContent: "center" }}
            >
              <Ionicons name="close" size={24} color={theme.textMuted} />
            </TouchableOpacity>
          </View>

          <Text style={{
            fontFamily: theme.font.regular, fontSize: theme.size.sm, color: theme.textMuted,
            lineHeight: 20, marginBottom: theme.space.lg,
          }}>
            After they accept, they see your bracelets live and get your fall alerts. They also get an email.
          </Text>

          <ErrorBox message={invite.error?.message} />
          <Banner variant="success" message={sentTo && `Invitation sent to ${sentTo}.`} />

          <AuthInput
            label="Username"
            icon="person-outline"
            placeholder="e.g. maria_ivanova"
            value={username}
            onChangeText={setUsername}
            autoComplete="off"
            error={fieldError}
            hint="Their CaTch username, not their email."
            returnKeyType="send"
            onSubmitEditing={onSubmit}
          />

          <PrimaryButton title="Send invitation" onPress={onSubmit} loading={invite.isPending} />
        </View>
      </KeyboardAvoidingView>
    </Modal>
  );
}
