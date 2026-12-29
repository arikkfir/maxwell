package gmessages

import (
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

const (
	// The protocol numbers the statuses of outgoing messages below the first of these, those of incoming ones between
	// the two, and those of Google Messages' own notices from the second on.
	firstIncomingStatus = 100
	firstNoticeStatus   = 200
)

func isOutgoing(status gmproto.MessageStatusType) bool {
	return status > 0 && status < firstIncomingStatus
}

func isDeleted(status gmproto.MessageStatusType) bool {
	switch status {
	case gmproto.MessageStatusType_MESSAGE_DELETED, gmproto.MessageStatusType_OUTGOING_DELETED,
		gmproto.MessageStatusType_INCOMING_DELETED:
		return true
	}
	return false
}

// convertStatus answers how far a message got, and why it got no further where the status says so.
func convertStatus(status gmproto.MessageStatusType) (store.MessageState, string) {
	switch {
	case status >= firstNoticeStatus:
		return store.MessageStateNotice, ""
	case isOutgoing(status):
		return convertOutgoingStatus(status)
	default:
		return convertIncomingStatus(status)
	}
}

func convertOutgoingStatus(status gmproto.MessageStatusType) (store.MessageState, string) {
	switch status {
	case gmproto.MessageStatusType_OUTGOING_COMPLETE, gmproto.MessageStatusType_OUTGOING_NOT_DELIVERED_YET:
		return store.MessageStateSent, ""
	case gmproto.MessageStatusType_OUTGOING_DELIVERED:
		return store.MessageStateDelivered, ""
	case gmproto.MessageStatusType_OUTGOING_DISPLAYED:
		return store.MessageStateRead, ""
	case gmproto.MessageStatusType_OUTGOING_FAILED_TOO_LARGE:
		return store.MessageStateFailed, "It is too large."
	case gmproto.MessageStatusType_OUTGOING_FAILED_RECIPIENT_LOST_RCS,
		gmproto.MessageStatusType_OUTGOING_FAILED_NO_RETRY_NO_FALLBACK:
		return store.MessageStateFailed, "The other side can't get RCS messages now."
	case gmproto.MessageStatusType_OUTGOING_FAILED_RECIPIENT_LOST_ENCRYPTION, gmproto.MessageStatusType_OUTGOING_FAILED_TO_ENCRYPT,
		gmproto.MessageStatusType_OUTGOING_FAILED_RECIPIENT_DID_NOT_DECRYPT,
		gmproto.MessageStatusType_OUTGOING_FAILED_RECIPIENT_DID_NOT_DECRYPT_NO_MORE_RETRY:
		return store.MessageStateFailed, "Its encryption failed."
	case gmproto.MessageStatusType_OUTGOING_CANCELED:
		return store.MessageStateFailed, "It was cancelled."
	case gmproto.MessageStatusType_OUTGOING_FAILED_GENERIC, gmproto.MessageStatusType_OUTGOING_FAILED_EMERGENCY_NUMBER,
		gmproto.MessageStatusType_OUTGOING_FAILED_RECIPIENT_NEGATIVE_DELIVERY, gmproto.MessageStatusType_OUTGOING_RESTRICTED,
		gmproto.MessageStatusType_MESSAGE_STATUS_OUTGOING_FAILED_EMERGENCY_PROTOCOL_DETERMINATION_MESSAGE:
		return store.MessageStateFailed, "The carrier or the Pixel refused it."
	case gmproto.MessageStatusType_OUTGOING_SCHEDULED:
		return store.MessageStateSending, "Scheduled on the Pixel"
	default:
		return store.MessageStateSending, ""
	}
}

func convertIncomingStatus(status gmproto.MessageStatusType) (store.MessageState, string) {
	switch status {
	case gmproto.MessageStatusType_INCOMING_RETRYING_MANUAL_DOWNLOAD, gmproto.MessageStatusType_INCOMING_MANUAL_DOWNLOADING,
		gmproto.MessageStatusType_INCOMING_RETRYING_AUTO_DOWNLOAD, gmproto.MessageStatusType_INCOMING_AUTO_DOWNLOADING,
		gmproto.MessageStatusType_INCOMING_AWAITING_AUTO_DOWNLOAD:
		return store.MessageStateDownloading, ""
	case gmproto.MessageStatusType_INCOMING_YET_TO_MANUAL_DOWNLOAD:
		return store.MessageStateUndownloaded, "Download it on the Pixel."
	case gmproto.MessageStatusType_INCOMING_EXPIRED_OR_NOT_AVAILABLE:
		return store.MessageStateUndownloaded, "It expired before the Pixel downloaded it."
	case gmproto.MessageStatusType_INCOMING_FAILED_TO_DECRYPT, gmproto.MessageStatusType_INCOMING_DECRYPTION_ABORTED:
		return store.MessageStateUndownloaded, "The Pixel couldn't decrypt it."
	case gmproto.MessageStatusType_INCOMING_DOWNLOAD_FAILED, gmproto.MessageStatusType_INCOMING_DOWNLOAD_CANCELED,
		gmproto.MessageStatusType_INCOMING_DOWNLOAD_FAILED_TOO_LARGE,
		gmproto.MessageStatusType_INCOMING_DOWNLOAD_FAILED_SIM_HAS_NO_DATA,
		gmproto.MessageStatusType_INCOMING_DOWNLOAD_RESTRICTED:
		return store.MessageStateUndownloaded, "The Pixel couldn't download it."
	default:
		return store.MessageStateReceived, ""
	}
}

// isHiddenNotice tells of the notices that say nothing to the owner, such as that a conversation with one person began
// or went from SMS to RCS.
func isHiddenNotice(status gmproto.MessageStatusType, isGroup bool) bool {
	switch status {
	case gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_TEXT,
		gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_RCS,
		gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_ENCRYPTED_RCS,
		gmproto.MessageStatusType_TOMBSTONE_PROTOCOL_SWITCH_TO_ENCRYPTED_RCS_INFO,
		gmproto.MessageStatusType_TOMBSTONE_ONE_ON_ONE_SMS_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_ONE_ON_ONE_RCS_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_ENCRYPTED_ONE_ON_ONE_RCS_CREATED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_TEXT_TO_E2EE,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_E2EE_TO_TEXT,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_RCS_TO_E2EE,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_E2EE_TO_RCS:
		return !isGroup
	case gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_ENCRYPTED_GROUP_CREATED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_GROUP_PROTOCOL_SWITCH_E2EE_TO_RCS,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_GROUP_PROTOCOL_SWITCH_RCS_TO_E2EE,
		gmproto.MessageStatusType_TOMBSTONE_RCS_GROUP_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_MMS_GROUP_CREATED,
		gmproto.MessageStatusType_TOMBSTONE_SMS_BROADCAST_CREATED,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PARTICIPANT_THEME_CHANGE,
		gmproto.MessageStatusType_TOMBSTONE_SHOW_LINK_PREVIEWS,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_ACTIVE_SELF_IDENTITY_CHANGED:
		return true
	}
	return false
}
