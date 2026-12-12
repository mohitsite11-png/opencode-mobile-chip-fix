export const labels = [
  "Layout",
  "Typography",
  "Scrolling",
  "Composer",
  "Tools",
  "Requests",
  "Other",
] as const;
export type Label = (typeof labels)[number];
export type Media = {
  platform?: "ios" | "web";
  referenceSession?: string;
  fixtureNote?: string;
  appearance?: "light" | "dark";
  id: string;
  checkpoint: string;
  title: string;
  kind: "image" | "video";
  file: string;
  run: string;
  capturedAt: string;
  sourceRevision: string;
  sourceDirty: boolean;
  sourceFingerprint?: string;
  sourceChangedDuringCapture?: boolean;
  device: string;
};
export type Annotation = {
  id: string;
  mediaId: string;
  text: string;
  label: Label;
  resolved: boolean;
  x?: number;
  y?: number;
  time?: number;
  updatedAt: string;
};
export type Notebook = { revision: number; annotations: Annotation[] };
export type Catalog = { media: Media[]; notebook: Notebook };
