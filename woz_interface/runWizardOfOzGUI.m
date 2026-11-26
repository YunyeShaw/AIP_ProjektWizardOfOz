function app = runWizardOfOzGUI(varargin)
%RUNWIZARDOFOZGUI Start the Wizard-of-Oz controller (WizardOfOzGUI.mlapp + WozEngine).
%
%   runWizardOfOzGUI                                  % local test: MATLAB plays the audio
%   runWizardOfOzGUI('ParticipantID','P01')           % skip the participant ID dialog
%   runWizardOfOzGUI('UE5Port',7000)                  % UE5 mode (options as in WoZControl)
%   runWizardOfOzGUI('UE5Host','192.168.0.20','UE5Port',7000)
%
%   Use this instead of running the .mlapp directly: the .mlapp only contains the layout
%   (so App Designer can edit and save it freely); WozGuiController.m adds the behaviour.

app = WizardOfOzGUI;
ctrl = WozGuiController(app, varargin{:});
setappdata(app.UIFigure, 'WozController', ctrl);   % keeps the controller alive as long as the window
if nargout == 0, clear app; end
end
