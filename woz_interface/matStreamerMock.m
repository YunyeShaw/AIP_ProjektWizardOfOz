function matStreamerMock(action, oscPort, httpPort)
%MATSTREAMERMOCK Start/stop the fake mat_streamer (matstreamer_mock.py) in the background.
%   matStreamerMock('start')     % OSC/UDP 9001, HTTP 9090
%   runWizardOfOzGUI('Backend','matstreamer')
%   matStreamerMock('stop')
%   Log: logs/matstreamer_mock.log. Never run it next to the real mat_streamer (same ports).
if nargin < 1, action = 'start'; end
if nargin < 2, oscPort = 9001; end
if nargin < 3, httpPort = 9090; end
here = fileparts(mfilename('fullpath'));
py = fullfile(here,'matstreamer_mock.py');
system('pkill -f "matstreamer_mock.py" 2>/dev/null');
if strcmp(action,'start')
    if ~exist(fullfile(here,'logs'),'dir'), mkdir(fullfile(here,'logs')); end
    logf = fullfile(here,'logs','matstreamer_mock.log');
    system(sprintf('python3 "%s" %d %d > "%s" 2>&1 &', py, oscPort, httpPort, logf));
    pause(0.7);
    fprintf('[mat_streamer mock] started (OSC %d, HTTP %d, log: %s)\n', oscPort, httpPort, logf);
end
end
