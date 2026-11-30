classdef WozEngine < handle
%WOZENGINE Dialogue state machine, clip playback, UE5 link and logging (no UI).
%
%   Shared by WoZControl.m (programmatic GUI) and WizardOfOzGUI.mlapp.
%   The UI only calls the public methods below and reacts to the callbacks:
%
%     eng = WozEngine(WozEngine.defaultConfig('ParticipantID','P01'));
%     eng.OnState  = @(e) ...   % state / slots / intents changed -> rebuild buttons
%     eng.OnSaying = @(txt) ... % text of the clip the waiter is saying now
%     eng.OnLog    = @(row) ... % row: struct t,state,action,detail,clips,lat (strings)
%     eng.OnLink   = @(e) ...   % UE5 link status changed -> see linkStatus()
%     eng.begin();              % logs session start, connects to UE5 if UE5Port>0
%
%   Actions: choose(k) undo() restart() fallback() replay() stop() gesture(name)
%            note(text) handleKey(key) connect() close()
%
%   TCP protocol to UE5 (one JSON object per line) is documented in README.md.
%   Backend ('matstreamer'): OSC commands over UDP to the school's mat_streamer, see README.md.

    properties (SetAccess = private)
        T                    % dialogue tree (dialogueTree.m)
        G                    % gesture list
        cfg                  % options struct (see defaultConfig)
        state  = ''          % current dialogue state name
        dish   = ''
        drink  = ''
        lastClips = {}
        logFile = ''
        ueOK   = false       % true once UE5 has answered
        trail                % path so far: struct array state,dish,drink,clips,customer (1 = first question)
    end

    properties (Access = public)
        OnState  = @(~) []
        OnSaying = @(~) []
        OnLog    = @(~) []
        OnLink   = @(~) []
    end

    properties (Access = private)
        history = {}
        player  = []
        queue   = {}
        t0
        conn    = []
        tts     = []
        seq     = 0
        pending
        waitTimer = []
        closed  = false
        localAudio
        ueDriven
        msMode  = false         % Backend 'matstreamer'
        msUdp   = []            % UDP sender struct(kind,h), see openUdp
        msHttpOK = false        % last GET /state answered
        msAssets = {}           % file_ids reported by /state (empty = unknown)
        gmap                    % gesture name -> struct(channel,file_id)
        msLogSince = 0          % newest mat_streamer log timestamp (ms) already shown
        msLogSkip  = 0          % polls to skip after a failed GET /logs (avoids UI stalls)
        msLogWarned = false
    end

    methods (Static)
        function cfg = defaultConfig(varargin)
            %DEFAULTCONFIG Parse name/value options (same options as WoZControl).
            p = inputParser;
            here = fileparts(mfilename('fullpath'));
            p.addParameter('AudioDir',   fullfile(here,'audio'));
            p.addParameter('LogDir',     fullfile(here,'logs'));
            p.addParameter('UE5Host',    '127.0.0.1');
            p.addParameter('UE5Port',    0);
            p.addParameter('AudioOutput','');
            p.addParameter('DoneTimeout', 2.0);
            p.addParameter('UseTTS',     true);
            p.addParameter('ParticipantID', '');
            % MatStreamer backend (school runtime: OSC commands over UDP, state over HTTP)
            p.addParameter('Backend',    'tcp');        % 'tcp' = own JSON protocol, 'matstreamer'
            p.addParameter('MSHost',     '127.0.0.1');
            p.addParameter('MSPort',     9001);         % OSC command port of mat_streamer
            p.addParameter('MSHttpPort', 9090);         % HTTP state server of mat_streamer
            p.addParameter('Character',  'Taro');       % character name from config.json
            p.addParameter('GestureMapFile', '');       % JSON: gesture -> channel + file_id
            p.addParameter('Echo',       true);         % print every OSC command in the Command Window
            p.addParameter('TalkFace',   '');           % face asset looped while the waiter speaks ('' = off)
            p.parse(varargin{:});
            cfg = p.Results;
            cfg.Backend = validatestring(cfg.Backend, {'tcp','matstreamer'});
            if strcmp(cfg.Backend,'matstreamer')
                cfg.UE5Port = 0;                         % the TCP link is not used
                cfg.AudioOutput = 'matlab';              % MatStreamer sends animation only, no sound
            end
            if isempty(cfg.AudioOutput)
                if cfg.UE5Port > 0, cfg.AudioOutput = 'ue5'; else, cfg.AudioOutput = 'matlab'; end
            end
            cfg.AudioOutput = validatestring(cfg.AudioOutput, {'matlab','ue5','both'});
        end

        function M = defaultGestureMap()
            %DEFAULTGESTUREMAP gesture name -> MatStreamer channel and file_id.
            %   file_id is the .mat file name (without extension) in data/body or data/face.
            %   Guess: file_id = gesture name. Override with the 'GestureMapFile' option (JSON):
            %   {"nod":{"channel":"body","file_id":"M_Nod"}, "idle":{"channel":"body","file_id":""}}
            %   An empty file_id means "stop that channel" (used for idle).
            G = WozEngine.gestureList();
            M = containers.Map('KeyType','char','ValueType','any');
            for k = 1:numel(G)
                M(G(k).name) = struct('channel','body','file_id',G(k).name);
            end
            M('idle') = struct('channel','body','file_id','');
        end

        function G = gestureList()
            % name = what UE5 receives; key = keyboard shortcut. Edit freely.
            G = struct('name',{'nod','shake_head','smile','listen','think','point_menu','wave','idle'}, ...
                       'label',{'Nod','Shake head','Smile','Listen','Think','Point at menu','Wave','Back to idle'}, ...
                       'key',{'q','w','e','a','d','z','x','c'});
        end
    end

    methods
        function obj = WozEngine(cfg)
            if nargin < 1, cfg = WozEngine.defaultConfig(); end
            if isempty(cfg.ParticipantID), cfg.ParticipantID = 'P00'; end
            obj.cfg = cfg;
            obj.localAudio = any(strcmp(cfg.AudioOutput, {'matlab','both'}));
            obj.ueDriven   = any(strcmp(cfg.AudioOutput, {'ue5','both'})) && cfg.UE5Port > 0;
            obj.msMode     = strcmp(cfg.Backend, 'matstreamer');
            obj.gmap       = WozEngine.defaultGestureMap();
            if ~isempty(cfg.GestureMapFile), obj.loadGestureMap(cfg.GestureMapFile); end
            obj.T = dialogueTree();
            obj.G = WozEngine.gestureList();
            obj.state = obj.T.start;
            obj.trail = obj.firstStep();
            obj.t0 = tic;
            obj.pending = struct('seq',{},'clip',{},'tSent',{});   % play commands awaiting "done"

            if ~exist(cfg.LogDir,'dir'), mkdir(cfg.LogDir); end
            stamp = char(datetime('now','Format','yyyyMMdd_HHmmss'));
            obj.logFile = fullfile(cfg.LogDir, sprintf('%s_%s.csv', cfg.ParticipantID, stamp));
            fid = fopen(obj.logFile,'w');
            fprintf(fid,'wallclock,t_sec,state,action,detail,clips,seq,latency_ms\n'); fclose(fid);

            if obj.localAudio && cfg.UseTTS && ispc
                try
                    NET.addAssembly('System.Speech');
                    obj.tts = System.Speech.Synthesis.SpeechSynthesizer;
                catch
                    obj.tts = [];
                end
            end
        end

        function begin(obj)
            %BEGIN Call once after the On* callbacks are set.
            if obj.msMode
                obj.logEvent('session','start',sprintf('audio=%s matstreamer=%s:%d http=%d char=%s', ...
                    obj.cfg.AudioOutput,obj.cfg.MSHost,obj.cfg.MSPort,obj.cfg.MSHttpPort,obj.cfg.Character),{});
            else
                obj.logEvent('session','start',sprintf('audio=%s ue5=%s:%d', ...
                    obj.cfg.AudioOutput,obj.cfg.UE5Host,obj.cfg.UE5Port),{});
            end
            obj.OnState(obj);
            if obj.msMode || obj.cfg.UE5Port > 0, obj.connect(); else, obj.OnLink(obj); end
        end

        function close(obj)
            if obj.closed, return; end
            obj.stopAudio(false);
            obj.logEvent(obj.state,'session','end',{});
            if ~isempty(obj.conn), try, configureCallback(obj.conn,'off'); catch, end, end %#ok<*NOCOMMA>
            obj.conn = [];
            if ~isempty(obj.msUdp) && strcmp(obj.msUdp.kind,'java'), try, obj.msUdp.h.close(); catch, end, end
            obj.msUdp = [];
            obj.closed = true;
        end

        function delete(obj)
            try, obj.close(); catch, end
        end

        % ---------- read-only helpers for the UI ----------
        function s = title(obj),   s = obj.T.states.(obj.state).title; end
        function I = intents(obj), I = obj.T.states.(obj.state).intents; end

        function O = waiterOptions(obj)
            %WAITEROPTIONS What the avatar would say for each button of the current state.
            %   Fields: full (all clip texts), first (first clip text), more (number of further clips),
            %   note (slot the choice sets, e.g. 'salmon'), customer (customer intent behind it),
            %   next (next state), clips (clip IDs).
            S = obj.T.states.(obj.state);
            O = struct('full',{},'first',{},'more',{},'note',{},'customer',{},'next',{},'clips',{});
            for k = 1:numel(S.intents)
                it = S.intents(k);
                dish = obj.dish; drink = obj.drink; note = '';
                for s = 1:2:numel(it.set)
                    if strcmp(it.set{s},'dish'), dish = it.set{s+1}; else, drink = it.set{s+1}; end
                    note = strrep(it.set{s+1},'_',' ');
                end
                clips = obj.resolveClips(it.play, dish, drink);
                txt = cell(size(clips));
                for q = 1:numel(clips)
                    txt{q} = clips{q};
                    if isKey(obj.T.clips,clips{q}), txt{q} = obj.T.clips(clips{q}); end
                end
                if any(strcmp(it.play,'$CONFIRM')), note = ''; end   % the confirmation text names the slots
                O(end+1) = struct('full',strjoin(txt,' '),'first',txt{1},'more',numel(txt)-1, ...
                    'note',note,'customer',it.label,'next',it.next,'clips',{clips}); %#ok<AGROW>
            end
        end

        function [txt, rgb] = linkStatus(obj)
            c = obj.cfg;
            if obj.msMode
                where = sprintf('%s:%d  %s', c.MSHost, c.MSPort, c.Character);
                if isempty(obj.msUdp)
                    txt = ['MatStreamer: not connected  ' where]; rgb = [.8 0 0];
                elseif obj.ueOK
                    txt = ['MatStreamer: ready  ' where]; rgb = [0 .55 0];
                elseif obj.msHttpOK
                    txt = ['MatStreamer: loading assets  ' where]; rgb = [.85 .45 0];
                else
                    txt = ['MatStreamer: no HTTP reply  ' where]; rgb = [.85 .45 0];
                end
            elseif c.UE5Port <= 0
                txt = 'UE5: off (local audio)'; rgb = [.4 .4 .4];
            elseif isempty(obj.conn)
                txt = sprintf('UE5: not connected  %s:%d',c.UE5Host,c.UE5Port); rgb = [.8 0 0];
            elseif obj.ueOK
                txt = sprintf('UE5: connected  %s:%d  (audio: %s)',c.UE5Host,c.UE5Port,c.AudioOutput);
                rgb = [0 .55 0];
            else
                txt = sprintf('UE5: no reply  %s:%d  (audio: %s)',c.UE5Host,c.UE5Port,c.AudioOutput);
                rgb = [.85 .45 0];
            end
        end

        function lines = pollMsLogs(obj)
            %POLLMSLOGS New lines of mat_streamer's own log (GET /logs?since=<ms>), oldest first.
            %   Format: "HH:mm:ss [Module] message". Returns {} when nothing new or no reply.
            lines = {};
            if ~obj.msMode || obj.closed, return; end
            if obj.msLogSkip > 0, obj.msLogSkip = obj.msLogSkip - 1; return; end
            c = obj.cfg;
            try
                url = sprintf('http://%s:%d/logs?since=%.0f', c.MSHost, c.MSHttpPort, obj.msLogSince);
                s = webread(url, weboptions('Timeout',0.5,'ContentType','json'));
            catch
                obj.msLogSkip = 4;                       % try again in a few polls
                if ~obj.msLogWarned
                    obj.msLogWarned = true;
                    lines = {sprintf('%s [WozEngine] no reply from http://%s:%d/logs', ...
                        char(datetime('now','Format','HH:mm:ss')), c.MSHost, c.MSHttpPort)};
                end
                return
            end
            obj.msLogWarned = false;
            if ~isfield(s,'logs') || isempty(s.logs), return; end
            L = s.logs;
            if iscell(L), L = [L{:}]; end
            lines = cell(1,numel(L));
            for i = 1:numel(L)
                e = L(i);
                t = datetime(e.timestamp/1000, 'ConvertFrom','posixtime', 'TimeZone','local', 'Format','HH:mm:ss');
                lvl = ''; if isfield(e,'level') && ~strcmpi(e.level,'INFO'), lvl = [upper(e.level) ' ']; end
                lines{i} = sprintf('%s %s[%s] %s', char(t), lvl, e.module, e.message);
                obj.msLogSince = max(obj.msLogSince, e.timestamp);
            end
        end

        % ---------- dialogue actions ----------
        function choose(obj, k)
            S = obj.T.states.(obj.state);
            if k > numel(S.intents) || k < 1, return; end
            it = S.intents(k);
            obj.history{end+1} = struct('state',obj.state,'dish',obj.dish,'drink',obj.drink);
            prev = obj.state;
            for s = 1:2:numel(it.set)
                obj.(it.set{s}) = it.set{s+1};
            end
            clips = obj.resolveClips(it.play);
            obj.state = it.next;
            obj.trail(end+1) = struct('state',obj.state,'dish',obj.dish,'drink',obj.drink, ...
                'clips',{clips},'customer',it.label);
            obj.logEvent(prev,'intent',it.label,clips);
            obj.playClips(clips,'play');
            obj.OnState(obj);
        end

        function fallback(obj)
            obj.logEvent(obj.state,'fallback','unsupported reply',{obj.T.fallbackClip});
            obj.playClips({obj.T.fallbackClip},'play');
        end

        function undo(obj)
            if isempty(obj.history), return; end
            h = obj.history{end}; obj.history(end) = [];
            obj.stopAudio(false);
            obj.state = h.state; obj.dish = h.dish; obj.drink = h.drink;
            obj.trail(end) = [];
            obj.lastClips = obj.trail(end).clips;
            obj.logEvent(obj.state,'undo','',{});
            obj.OnState(obj);
        end

        function restart(obj)
            obj.state = obj.T.start; obj.dish = ''; obj.drink = ''; obj.history = {};
            obj.trail = obj.firstStep();
            obj.logEvent(obj.state,'start_dialogue','',obj.T.startClips);
            obj.playClips(obj.T.startClips,'play');
            obj.OnState(obj);
        end

        function jumpTo(obj, i)
            %JUMPTO Go back to step i of the trail (1 = the first question). Nothing is played:
            %   press Replay to let the avatar say that line again.
            if i < 1 || i >= numel(obj.trail), return; end
            obj.stopAudio(false);
            e = obj.trail(i);
            obj.trail = obj.trail(1:i);
            obj.history = obj.history(1:i-1);
            obj.state = e.state; obj.dish = e.dish; obj.drink = e.drink;
            obj.lastClips = e.clips;
            obj.logEvent(obj.state,'jump',sprintf('back to step %d',i),e.clips);
            obj.OnState(obj);
        end

        function replay(obj)
            obj.playClips(obj.lastClips,'replay');
        end

        function stop(obj)
            obj.stopAudio(true);
        end

        function gesture(obj, name)
            if obj.msMode, obj.msGesture(name); return; end
            sq = obj.sendUE5(struct('event','gesture','name',name));
            obj.logEvent(obj.state,'gesture',name,{},sq);
        end

        function note(obj, text)
            if ~isempty(text), obj.logEvent(obj.state,'note',text,{}); end
        end

        function handled = handleKey(obj, k)
            %HANDLEKEY Keyboard shortcuts: 1-9 intents, gesture keys, f r s backspace.
            handled = true;
            if isscalar(k) && k>='1' && k<='9'
                obj.choose(str2double(k));
            elseif strncmp(k,'numpad',6)
                obj.choose(str2double(k(end)));
            else
                gi = find(strcmp({obj.G.key},k),1);
                if ~isempty(gi), obj.gesture(obj.G(gi).name); return; end
                switch k
                    case 'f',         obj.fallback();
                    case 'r',         obj.replay();
                    case 's',         obj.stop();
                    case 'backspace', obj.undo();
                    otherwise,        handled = false;
                end
            end
        end

        % ---------- UE5 link ----------
        function connect(obj)
            if obj.msMode, obj.msConnect(); return; end
            if obj.cfg.UE5Port <= 0, return; end
            if ~isempty(obj.conn), try, configureCallback(obj.conn,'off'); catch, end, end
            obj.conn = []; obj.ueOK = false;
            try
                c = tcpclient(obj.cfg.UE5Host, obj.cfg.UE5Port, 'ConnectTimeout', 3);
                configureTerminator(c, 'LF');
                configureCallback(c, 'terminator', @(src,~) obj.onTcp(src));
                obj.conn = c;
                obj.logEvent(obj.state,'ue5_connect','ok',{});
                obj.doPing();
            catch err
                obj.logEvent(obj.state,'ue5_connect',['failed: ' err.message],{});
            end
            obj.OnLink(obj);
        end
    end

    methods (Access = private)
        function doPing(obj)
            sq = obj.sendUE5(struct('event','ping'));
            obj.pending(end+1) = struct('seq',sq,'clip','__ping__','tSent',toc(obj.t0));
        end

        function e = firstStep(obj)
            e = struct('state',obj.T.start,'dish','','drink','','clips',{obj.T.startClips},'customer','');
        end

        function clips = resolveClips(obj, play, dish, drink)
            if nargin < 3, dish = obj.dish; drink = obj.drink; end
            clips = play;
            for q = 1:numel(clips)
                if strcmp(clips{q},'$CONFIRM')
                    d = dish; if isempty(d), d = 'pasta'; end
                    dr = drink; if isempty(dr), dr = 'none'; end
                    clips{q} = sprintf('C_%s_%s', d, dr);
                end
            end
        end

        % ---------- clip playback / sequencing ----------
        function playClips(obj, clips, why)
            if isempty(clips), return; end
            obj.stopAudio(false);
            obj.lastClips = clips;
            obj.queue = clips;
            if strcmp(why,'replay'), obj.logEvent(obj.state,'replay','',clips); end
            obj.playNext();
        end

        function playNext(obj)
            if obj.closed, return; end
            if isempty(obj.queue), obj.msTalk(false); return; end   % queue finished: mouth closed
            id = obj.queue{1}; obj.queue(1) = [];
            obj.msTalk(true);
            txt = '';
            if isKey(obj.T.clips,id), txt = obj.T.clips(id); end
            obj.OnSaying(sprintf('[%s]  %s', id, txt));

            dur = obj.clipDuration(id, txt);
            ueActive = obj.ueDriven && ~isempty(obj.conn);
            if ueActive
                sq = obj.sendUE5(struct('event','play','clip',id,'state',obj.state, ...
                    'dish',obj.dish,'drink',obj.drink,'text',txt,'duration',dur));
                obj.pending(end+1) = struct('seq',sq,'clip',id,'tSent',toc(obj.t0));
                obj.logEvent(obj.state,'ue5_play',id,{},sq);
                obj.armTimeout(sq, id, dur + obj.cfg.DoneTimeout);   % UE5 "done" advances the queue
            end
            if obj.localAudio
                obj.playLocal(id, txt, ~ueActive);          % local audio advances only if UE5 doesn't
            elseif ~ueActive
                obj.playNext();
            end
        end

        function playLocal(obj, id, txt, chain)
            f = fullfile(obj.cfg.AudioDir,[id '.wav']);
            if isfile(f)
                [y,fs] = audioread(f);
                obj.player = audioplayer(y,fs);
                play(obj.player);
                % advance with a timer instead of StopFcn: on macOS StopFcn can fire
                % right after play(), which made the next clip start immediately
                if chain, obj.armLocalTimer(size(y,1)/fs + 0.15); end
            elseif obj.cfg.UseTTS && ismac
                system('killall say 2>/dev/null');
                system(['say "' strrep(txt,'"','') '" &']);
                if chain, obj.armLocalTimer(obj.clipDuration(id,txt)); end
            elseif ~isempty(obj.tts)
                obj.tts.SpeakAsyncCancelAll();
                obj.tts.SpeakAsync(txt);
                if chain, obj.armLocalTimer(obj.clipDuration(id,txt)); end
            else
                fprintf('[WoZ] missing audio %s : %s\n', f, txt);
                if chain, obj.playNext(); end
            end
        end

        function onLocalDone(obj)
            obj.playNext();          % next clip, or (queue empty) close the mouth
        end

        function d = clipDuration(obj, id, txt)
            f = fullfile(obj.cfg.AudioDir,[id '.wav']);
            if isfile(f)
                info = audioinfo(f); d = info.Duration;
            else
                d = 0.5 + 0.07*numel(txt);       % rough speech-length estimate
            end
        end

        function armTimeout(obj, sq, id, secs)
            obj.clearTimer();
            obj.waitTimer = timer('StartDelay',round(secs,3),'TimerFcn',@(~,~) obj.onTimeout(sq,id));
            start(obj.waitTimer);
        end

        function armLocalTimer(obj, secs)
            obj.clearTimer();
            obj.waitTimer = timer('StartDelay',round(secs,3),'TimerFcn',@(~,~) obj.onLocalDone());
            start(obj.waitTimer);
        end

        function clearTimer(obj)
            if ~isempty(obj.waitTimer) && isvalid(obj.waitTimer)
                stop(obj.waitTimer); delete(obj.waitTimer);
            end
            obj.waitTimer = [];
        end

        function onTimeout(obj, sq, id)
            if obj.closed, return; end
            idx = find([obj.pending.seq]==sq, 1);
            if isempty(idx), return; end                 % done already arrived
            obj.pending(idx) = [];
            obj.logEvent(obj.state,'ue5_timeout',id,{},sq);
            obj.ueOK = false; obj.OnLink(obj);
            obj.playNext();
        end

        function stopAudio(obj, logIt)
            obj.queue = {};
            obj.clearTimer();
            if ~isempty(obj.player) && isvalid(obj.player) && isplaying(obj.player)
                obj.player.StopFcn = '';
                stop(obj.player);
            end
            if ~isempty(obj.tts), obj.tts.SpeakAsyncCancelAll(); end
            if ismac && obj.localAudio, system('killall say 2>/dev/null'); end
            if ~isempty(obj.pending)
                obj.pending = obj.pending(strcmp({obj.pending.clip},'__ping__'));
                obj.sendUE5(struct('event','stop'));
            end
            if obj.msMode
                if logIt   % Stop button: everything of this character
                    obj.msSend(sprintf('/stop,%s', obj.cfg.Character));
                else       % new reply / undo: only end the talking face
                    obj.msTalk(false);
                end
            end
            if logIt, obj.logEvent(obj.state,'stop','',{}); end
        end

        % ---------- MatStreamer link (OSC commands over UDP, state over HTTP) ----------
        function msConnect(obj)
            c = obj.cfg;
            obj.ueOK = false; obj.msHttpOK = false;
            try
                % sender: udpport (Instrument Control Toolbox) > Java socket > nc (macOS/Linux)
                if isempty(obj.msUdp), obj.msUdp = WozEngine.openUdp(); end
                obj.logEvent(obj.state,'ms_connect',sprintf('udp(%s) -> %s:%d',obj.msUdp.kind,c.MSHost,c.MSPort),{});
            catch err
                obj.msUdp = [];
                obj.logEvent(obj.state,'ms_connect',['failed: ' err.message],{});
                obj.OnLink(obj); return
            end
            try
                url = sprintf('http://%s:%d/state', c.MSHost, c.MSHttpPort);
                s = webread(url, weboptions('Timeout',1.5,'ContentType','json'));
                obj.msHttpOK = true;
                obj.msAssets = {};
                if isfield(s,'assets') && ~isempty(s.assets)
                    obj.msAssets = arrayfun(@(a) a.file_id, s.assets, 'UniformOutput', false);
                end
                ready = isfield(s,'preloadComplete') && s.preloadComplete;
                osc   = isfield(s,'oscConnected') && s.oscConnected;
                obj.ueOK = ready && osc;
                obj.logEvent(obj.state,'ms_state',sprintf('osc=%d preload=%d assets=%d', ...
                    osc, ready, numel(obj.msAssets)),{});
            catch err
                obj.logEvent(obj.state,'ms_state',['no reply: ' err.message],{});
            end
            obj.OnLink(obj);
        end

        function ok = msSend(obj, cmd)
            %MSSEND One OSC command as plain CSV text (mat_streamer accepts it, see api-detail).
            ok = false;
            if isempty(obj.msUdp), return; end
            try
                WozEngine.sendUdp(obj.msUdp, cmd, obj.cfg.MSHost, obj.cfg.MSPort);
                ok = true;
                if obj.cfg.Echo
                    fprintf('[OSC -> %s:%d]  %s\n', obj.cfg.MSHost, obj.cfg.MSPort, cmd);
                end
            catch err
                obj.logEvent(obj.state,'ms_send_failed',err.message,{});
            end
        end

        function msGesture(obj, name)
            c = obj.cfg;
            if ~isKey(obj.gmap, name)
                obj.logEvent(obj.state,'gesture_unmapped',name,{}); return
            end
            m = obj.gmap(name);
            if isempty(m.file_id)
                cmd = sprintf('/stop,%s,%s', c.Character, m.channel);
            else
                cmd = sprintf('/play,%s,%s,%s,0,0,0', c.Character, m.channel, m.file_id);
                if ~isempty(obj.msAssets) && ~any(strcmp(obj.msAssets, m.file_id))
                    obj.logEvent(obj.state,'ms_unknown_asset',m.file_id,{});
                end
            end
            obj.seq = obj.seq + 1;
            ok = obj.msSend(cmd);
            if ~ok, cmd = ['(not sent) ' cmd]; end
            obj.logEvent(obj.state,'gesture',[name ' ' cmd],{},obj.seq);
        end

        function msTalk(obj, on)
            %MSTALK Loop the TalkFace asset while the waiter speaks (optional).
            c = obj.cfg;
            if ~obj.msMode || isempty(c.TalkFace), return; end
            if on
                obj.msSend(sprintf('/play,%s,face,%s,0,0,1', c.Character, c.TalkFace));
            else
                obj.msSend(sprintf('/stop,%s,face', c.Character));
            end
        end

        function loadGestureMap(obj, file)
            try
                J = jsondecode(fileread(file));
                names = fieldnames(J);
                for i = 1:numel(names)
                    e = J.(names{i});
                    ch = 'body'; if isfield(e,'channel'), ch = e.channel; end
                    fid = ''; if isfield(e,'file_id'), fid = e.file_id; end
                    obj.gmap(names{i}) = struct('channel',ch,'file_id',fid);
                end
            catch err
                warning('WozEngine:gestureMap','Could not read %s: %s', file, err.message);
            end
        end

        % ---------- TCP link to UE5 ----------
        function sq = sendUE5(obj, msg)
            sq = NaN;
            if isempty(obj.conn), return; end
            obj.seq = obj.seq + 1; sq = obj.seq;
            msg.seq = sq;
            msg.t = round(toc(obj.t0),4);
            try
                writeline(obj.conn, jsonencode(msg));
            catch err
                obj.logEvent(obj.state,'ue5_send_failed',err.message,{});
                obj.conn = []; obj.ueOK = false; obj.OnLink(obj);
            end
        end

        function onTcp(obj, src)
            if obj.closed, return; end
            while src.NumBytesAvailable > 0
                line = strtrim(char(readline(src)));
                if isempty(line), continue; end
                try
                    m = jsondecode(line);
                catch
                    obj.logEvent(obj.state,'ue5_bad_msg',line,{}); continue
                end
                if ~isfield(m,'event'), continue; end
                sq = NaN; if isfield(m,'seq'), sq = m.seq; end
                clip = ''; if isfield(m,'clip'), clip = m.clip; end
                idx = find([obj.pending.seq]==sq, 1);
                lat = NaN;
                if ~isempty(idx), lat = 1000*(toc(obj.t0) - obj.pending(idx).tSent); end
                obj.ueOK = true; obj.OnLink(obj);
                switch m.event
                    case 'started'
                        obj.logEvent(obj.state,'ue5_started',clip,{},sq,lat);
                    case 'done'
                        obj.logEvent(obj.state,'ue5_done',clip,{},sq,lat);
                        if ~isempty(idx)
                            obj.pending(idx) = [];
                            obj.clearTimer();
                            obj.playNext();
                        end
                    case 'pong'
                        obj.logEvent(obj.state,'ue5_pong','',{},sq,lat);
                        if ~isempty(idx), obj.pending(idx) = []; end
                    otherwise
                        obj.logEvent(obj.state,['ue5_' m.event],clip,{},sq,lat);
                end
            end
        end

        % ---------- logging ----------
        function logEvent(obj, state, action, detail, clips, sq, lat)
            if nargin < 6, sq = NaN; end
            if nargin < 7, lat = NaN; end
            t = toc(obj.t0);
            wc = char(datetime('now','Format','yyyy-MM-dd HH:mm:ss.SSS'));
            cl = strjoin(clips,'+');
            fid = fopen(obj.logFile,'a');
            fprintf(fid,'%s,%.3f,%s,%s,"%s",%s,%s,%s\n', wc, t, state, action, ...
                strrep(detail,'"',''''), cl, WozEngine.numStr(sq), WozEngine.numStr(lat,'%.1f'));
            fclose(fid);
            obj.OnLog(struct('t',sprintf('%.2f',t),'state',state,'action',action, ...
                'detail',detail,'clips',cl,'lat',WozEngine.numStr(lat,'%.0f')));
        end
    end

    methods (Static, Access = private)
        function u = openUdp()
            if exist('udpport','file') == 2 || exist('udpport','builtin') == 5
                try, u = struct('kind','udpport','h',udpport('datagram','IPV4')); return, catch, end %#ok<*NOCOMMA>
            end
            if usejava('jvm')
                u = struct('kind','java','h',java.net.DatagramSocket()); return
            end
            if ispc, error('WozEngine:udp','No UDP sender available (needs Instrument Control Toolbox or Java).'); end
            u = struct('kind','nc','h',[]);      % macOS/Linux: pipe to nc
        end

        function sendUdp(u, cmd, host, port)
            switch u.kind
                case 'udpport'
                    write(u.h, uint8(cmd), 'uint8', host, port);
                case 'java'
                    b = int8(cmd);
                    u.h.send(java.net.DatagramPacket(b, numel(b), java.net.InetAddress.getByName(host), port));
                case 'nc'
                    [st,out] = system(sprintf('printf ''%%s'' ''%s'' | nc -u -w0 %s %d', ...
                        strrep(cmd,'''',''), host, port));
                    if st ~= 0, error('WozEngine:udp','nc failed: %s', strtrim(out)); end
            end
        end

        function s = numStr(x, fmt)
            if nargin < 2, fmt = '%d'; end
            if isempty(x) || isnan(x), s = ''; else, s = sprintf(fmt, x); end
        end
    end
end
