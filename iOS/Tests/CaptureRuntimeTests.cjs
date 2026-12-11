// Run with: node --test iOS/Tests/CaptureRuntimeTests.cjs
// Synthetic PCM and mocked WebKit only; no microphone, model, or network access.
const assert = require('node:assert/strict');
const { test } = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const html = fs.readFileSync(path.join(__dirname, '../Keyboard/Resources/capture.html'), 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];

function harness(getUserMedia) {
  const messages = [], timers = new Map(), contexts = [], events = {};
  let now = 0, timerID = 0;
  const track = { stopped: false, stop() { this.stopped = true; }, onended: null };
  const stream = { getTracks: () => [track], getAudioTracks: () => [track] };
  class AudioContext {
    constructor() { this.sampleRate = 48000; this.state = 'suspended'; contexts.push(this); }
    async resume() { this.state = 'running'; }
    async close() { this.state = 'closed'; }
    createScriptProcessor() { return this.processor = { connect() {}, disconnect() {} }; }
    createGain() { return { gain: {}, connect() {}, disconnect() {} }; }
    createMediaStreamSource() { return { connect() {}, disconnect() {} }; }
  }
  const sandbox = {
    window: {
      webkit: { messageHandlers: { capture: { postMessage: message => messages.push(message) } } },
      addEventListener: (name, callback) => { events[name] = callback; }
    },
    navigator: { audioSession: { type: 'auto' }, mediaDevices: { getUserMedia: getUserMedia || (async () => stream) } },
    performance: { now: () => now }, AudioContext,
    setInterval: callback => { timers.set(++timerID, callback); return timerID; },
    clearInterval: id => timers.delete(id),
    btoa: value => Buffer.from(value, 'binary').toString('base64')
  };
  const context = vm.createContext(sandbox);
  vm.runInContext(script, context);
  return {
    api: sandbox.window.FreeFlowCapture, Resampler: vm.runInContext('PCMResampler', context),
    messages, contexts, track, stream, timers, events,
    elapse(milliseconds) { now += milliseconds; for (const callback of [...timers.values()]) callback(); }
  };
}

const settle = async () => { for (let index = 0; index < 5; index++) await Promise.resolve(); };
const feed = (context, values) => context.processor.onaudioprocess({ inputBuffer: { getChannelData: () => values } });

test('page initialization never requests the microphone or creates an audio context', () => {
  let requests = 0;
  const h = harness(async () => { requests++; throw new Error('unexpected microphone request'); });
  assert.equal(requests, 0);
  assert.equal(h.contexts.length, 0);
  assert.equal(h.timers.size, 0);
  assert.equal(h.messages.length, 1);
  assert.equal(h.messages[0].type, 'ready');
});

function converted(Resampler, rate, source, chunkSize) {
  const resampler = new Resampler(rate);
  const result = [];
  for (let offset = 0; offset < source.length; offset += chunkSize) {
    result.push(...resampler.push(source.subarray(offset, offset + chunkSize)));
    assert.ok(resampler.buffer.length <= 66, 'only filter history should remain buffered');
  }
  result.push(...resampler.flush());
  assert.equal(resampler.flush().length, 0, 'flush is idempotent');
  return result;
}

test('resampling preserves duration and phase across 44.1/48 kHz packet boundaries', () => {
  const { Resampler } = harness();
  for (const rate of [44100, 48000]) {
    const source = Float32Array.from({ length: rate + 137 }, (_, index) => 0.4 * Math.sin(2 * Math.PI * 997 * index / rate));
    const a = converted(Resampler, rate, source, 1024);
    const b = converted(Resampler, rate, source, 617);
    assert.equal(a.length, Math.floor(source.length * 16000 / rate));
    assert.deepEqual(a, b, 'packet boundaries must not alter audio');
    assert.ok(a.every(sample => Number.isInteger(sample) && sample >= -32768 && sample <= 32767));
  }
});

test('resampler rejects out-of-band energy instead of aliasing it into speech', () => {
  const { Resampler } = harness();
  const rms = frequency => {
    const source = Float32Array.from({ length: 48000 }, (_, index) => 0.5 * Math.sin(2 * Math.PI * frequency * index / 48000));
    const output = converted(Resampler, 48000, source, 1024).slice(100, -100);
    return Math.sqrt(output.reduce((sum, sample) => sum + (sample / 32768) ** 2, 0) / output.length);
  };
  assert.ok(rms(1000) > 0.34);
  assert.ok(rms(12000) < 0.01);
});

test('stop flushes final PCM before acknowledging exact sequence and sample total', async () => {
  const h = harness();
  await h.api.start('session-A');
  const audioContext = h.contexts[0];
  feed(audioContext, new Float32Array(1024).fill(0.2));
  feed(audioContext, new Float32Array(17).fill(0.3));
  const beforeStop = h.messages.filter(message => message.type === 'audio').reduce((sum, message) => sum + message.sampleCount, 0);
  h.api.stop('session-A');
  await settle();
  const packets = h.messages.filter(message => message.type === 'audio');
  const final = h.messages.at(-1);
  assert.equal(final.type, 'stopped');
  assert.equal(final.nextSequence, packets.length);
  assert.equal(final.totalSamples, Math.floor(1041 / 3));
  assert.ok(final.totalSamples > beforeStop, 'filter tail must be delivered');
  assert.equal(packets.reduce((sum, packet) => sum + packet.sampleCount, 0), final.totalSamples);
  packets.forEach((packet, index) => {
    assert.equal(packet.sequence, index);
    assert.equal(packet.sessionID, 'session-A');
    assert.equal(Buffer.from(packet.data, 'base64').length, packet.sampleCount * 2);
  });
  assert.equal(h.track.stopped, true);
  assert.equal(audioContext.state, 'closed');
  assert.equal(h.timers.size, 0);
  assert.equal(audioContext.processor.onaudioprocess, null);
});

test('stale stop and heartbeat cannot control a different session', async () => {
  const h = harness();
  await h.api.start('session-new');
  h.api.stop('session-old');
  assert.equal(h.track.stopped, false);
  h.elapse(2500);
  h.api.heartbeat('session-old');
  h.elapse(1000);
  await settle();
  assert.equal(h.track.stopped, true);
  const failure = h.messages.at(-1);
  assert.equal(failure.sessionID, 'session-new');
  assert.equal(failure.reason, 'heartbeat-expired');
});

test('cancel during pending permission stops tracks when permission eventually resolves', async () => {
  let resolve;
  const h = harness(() => new Promise(continuation => { resolve = continuation; }));
  const starting = h.api.start('session-A');
  h.api.cancel('session-A');
  resolve(h.stream);
  await starting;
  await settle();
  assert.equal(h.track.stopped, true);
  assert.equal(h.contexts.length, 0);
  assert.equal(h.messages.some(message => message.type === 'started'), false);
  assert.equal(h.timers.size, 0);
});

test('late cancelled-session permission cannot replace a newer capture', async () => {
  const pending = [];
  const h = harness(() => new Promise(resolve => pending.push(resolve)));
  const first = h.api.start('session-old');
  h.api.cancel('session-old');
  await settle();
  const second = h.api.start('session-new');
  const oldTrack = { stopped: false, stop() { this.stopped = true; } };
  pending[1](h.stream);
  await second;
  pending[0]({ getTracks: () => [oldTrack], getAudioTracks: () => [oldTrack] });
  await first;
  assert.equal(oldTrack.stopped, true);
  assert.equal(h.track.stopped, false);
  assert.equal(h.contexts.length, 1);
  feed(h.contexts[0], new Float32Array(1024).fill(0.2));
  assert.ok(h.messages.filter(message => message.type === 'audio').every(message => message.sessionID === 'session-new'));
  h.api.stop('session-new');
  await settle();
  assert.equal(h.messages.at(-1).sessionID, 'session-new');
  assert.equal(h.messages.at(-1).type, 'stopped');
});

test('pagehide releases microphone and reports interruption', async () => {
  const h = harness();
  await h.api.start('session-A');
  h.events.pagehide();
  await settle();
  assert.equal(h.track.stopped, true);
  assert.equal(h.messages.at(-1).reason, 'page-hidden');
});
