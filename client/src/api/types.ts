export interface Capabilities {
  sendText: boolean;
  attachments: boolean;
  reactions: boolean;
  replies: boolean;
  editing: boolean;
  unsend: boolean;
  typingIndicators: boolean;
  markRead: boolean;
  compose: boolean;
  groupCompose: boolean;
  contacts: boolean;
}

export interface Contact {
  id: string;
  displayName: string;
  handles: string[];
  avatarUrl: string | null;
}

export interface ContactsResponse {
  version: string;
  contacts: Contact[] | null;
}

export type Service = "iMessage" | "SMS";

export type MessageStatus = "sending" | "sent" | "delivered" | "read" | "failed";

export interface Participant {
  id: string;
  displayName: string | null;
  handle: string;
  avatarUrl: string | null;
}

export interface Attachment {
  id: string;
  mimeType: string;
  fileName: string;
  byteSize: number;
  width: number | null;
  height: number | null;
  url: string;
}

export interface LinkPreview {
  url: string;
  title: string | null;
  description: string | null;
  siteName: string | null;
  image: string | null;
  icon: string | null;
}

export interface Message {
  id: string;
  conversationId: string;
  sender: Participant | null;
  isFromMe: boolean;
  text: string | null;
  attachments: Attachment[];
  sentAt: string;
  deliveredAt: string | null;
  readAt: string | null;
  service: Service;
  status: MessageStatus;
  clientId: string | null;
  reactions: Reaction[];
  replyTo: string | null;
  editedAt?: string | null;
  unsent?: boolean | null;
}

export type TapbackKind = "love" | "like" | "dislike" | "laugh" | "emphasize" | "question" | "emoji";

export interface Reaction {
  kind: TapbackKind;
  emoji?: string | null;
  sender: Participant | null;
  isFromMe: boolean;
  sentAt: string;
}

export interface Conversation {
  id: string;
  displayName: string | null;
  participants: Participant[];
  isGroup: boolean;
  lastMessage: Message | null;
  unreadCount: number;
  service: Service;
  pinned: boolean;
  muted?: boolean;
}

export type BridgeEvent =
  | { type: "messageCreated"; message: Message }
  | { type: "messageUpdated"; message: Message }
  | { type: "conversationUpdated"; conversation: Conversation }
  | { type: "contactsChanged"; version: string };
