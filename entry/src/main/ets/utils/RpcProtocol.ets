export const VPN_RPC_DESCRIPTOR: string = 'dev.gelis.wglink.VpnService';

export enum VpnRpcCode {
  START_TUNNEL = 1,
  STOP_TUNNEL = 2,
  GET_STATS = 3,
  TRIGGER_RECONNECT = 4,
  PING = 5,
  GET_PENDING_INTERACTION = 6,
  SUBMIT_AUTH_RESPONSE = 7,
  CONFIRM_SERVER_CERT = 8,
}

export interface RpcActionResult {
  ok: boolean;
  error: string;
}
