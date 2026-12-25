export interface Connection {
  authenticate(username: string, password: string): void;
  send(data: string): void;
  keepAlive(active: boolean): void;
  close(): void;
}

export function connect(host: string, port: number,
  onEvent: (event: string, bytes: ArrayBuffer) => void): Connection;
