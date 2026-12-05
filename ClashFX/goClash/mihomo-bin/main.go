package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/constant/features"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"
	"gopkg.in/yaml.v3"
)

const recoverySelectionsConfigKey = "x-clashfx-recovery-selections"

func main() {
	if len(os.Args) > 1 && os.Args[1] == listenerChildFlag {
		os.Exit(runListenerChild(os.Args[2:]))
	}
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("mihomo-bin", flag.ContinueOnError)
	flags.SetOutput(stderr)
	configFile := flags.String("f", "", "config file path")
	homeDir := flags.String("d", "", "config home directory")
	validateOnly := flags.Bool("t", false, "check configuration and exit")
	showFeatures := flags.Bool("features", false, "print compiled core capabilities and exit")
	if err := flags.Parse(args); err != nil {
		return 2
	}

	if *showFeatures {
		if err := json.NewEncoder(stdout).Encode(map[string]any{"features": features.Tags()}); err != nil {
			return 1
		}
		return 0
	}

	if *homeDir != "" {
		constant.SetHomeDir(*homeDir)
	}

	if *configFile != "" {
		if !filepath.IsAbs(*configFile) {
			currentDir, _ := os.Getwd()
			*configFile = filepath.Join(currentDir, *configFile)
		}
		constant.SetConfig(*configFile)
	} else {
		configPath := filepath.Join(constant.Path.HomeDir(), constant.Path.Config())
		constant.SetConfig(configPath)
	}

	cfg, err := executor.Parse()
	if err != nil {
		if *validateOnly {
			fmt.Fprintf(stderr, "Parse config error: %s\n", err.Error())
		} else {
			log.Errorln("Parse config error: %s", err.Error())
		}
		return 1
	}
	if err := validateTUNBuildCapability(cfg.General.Tun.Enable, cfg.General.Tun.Stack, features.WithGVisor); err != nil {
		fmt.Fprintf(stderr, "Core capability error: %s\n", err)
		return 1
	}

	recoverySelections, err := parseStartupRecoverySelections(constant.Path.Config())
	if err != nil {
		if *validateOnly {
			fmt.Fprintf(stderr, "Parse config error: %s\n", err.Error())
		} else {
			log.Errorln("Parse config error: %s", err.Error())
		}
		return 1
	}
	if *validateOnly {
		fmt.Fprintf(stdout, "configuration is valid: %s\n", constant.Path.Config())
		return 0
	}

	fmt.Fprintf(stdout, "mihomo-bin euid=%d uid=%d pid=%d\n", os.Geteuid(), os.Getuid(), os.Getpid())

	if owner := listenerOwner(os.Getenv, os.Geteuid()); owner != nil {
		executable, err := os.Executable()
		if err != nil {
			log.Warnln("Proxy listeners keep root ownership: %s", err)
		} else {
			inbound.SetSocketProvider(newListenerSocketProvider(executable, owner))
			fmt.Fprintf(stdout, "mihomo-bin proxy listener owner uid=%d\n", owner.Uid)
		}
	}

	if len(recoverySelections) > 0 {
		executor.SetStartupRecoverySelections(recoverySelections)
	}
	if err := hub.ApplyConfigAndValidate(cfg); err != nil {
		log.Errorln("Startup validation error: %s", err.Error())
		return 1
	}

	fmt.Fprintf(stdout, "mihomo-bin started, config: %s\n", constant.Path.Config())

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh
	return 0
}

func validateTUNBuildCapability(enabled bool, stack constant.TUNStack, withGVisor bool) error {
	if enabled && !withGVisor && (stack == constant.TunGvisor || stack == constant.TunMixed) {
		return fmt.Errorf("unsupported_tun_stack_build: %s TUN requires a core built with -tags with_gvisor", stack)
	}
	return nil
}

func parseStartupRecoverySelections(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read startup recovery selections: %w", err)
	}

	var document yaml.Node
	if err := yaml.Unmarshal(data, &document); err != nil {
		return nil, fmt.Errorf("parse startup recovery selections: %w", err)
	}
	if len(document.Content) != 1 || document.Content[0].Kind != yaml.MappingNode {
		return nil, fmt.Errorf("configuration root must be a mapping")
	}

	var selectionNode *yaml.Node
	root := document.Content[0]
	for index := 0; index+1 < len(root.Content); index += 2 {
		key := root.Content[index]
		if key.Kind != yaml.ScalarNode || key.Tag != "!!str" || key.Value != recoverySelectionsConfigKey {
			continue
		}
		if selectionNode != nil {
			return nil, fmt.Errorf("%s must not appear more than once", recoverySelectionsConfigKey)
		}
		selectionNode = root.Content[index+1]
	}
	if selectionNode == nil {
		return nil, nil
	}
	if selectionNode.Kind != yaml.MappingNode || selectionNode.Tag != "!!map" {
		return nil, fmt.Errorf("%s must be a mapping of group names to targets", recoverySelectionsConfigKey)
	}

	selections := make(map[string]string, len(selectionNode.Content)/2)
	for index := 0; index+1 < len(selectionNode.Content); index += 2 {
		group := selectionNode.Content[index]
		target := selectionNode.Content[index+1]
		if group.Kind != yaml.ScalarNode || group.Tag != "!!str" || group.Value == "" {
			return nil, fmt.Errorf("%s contains an empty or non-string group name", recoverySelectionsConfigKey)
		}
		if target.Kind != yaml.ScalarNode || target.Tag != "!!str" || target.Value == "" {
			return nil, fmt.Errorf("%s target for group %q must be a non-empty string", recoverySelectionsConfigKey, group.Value)
		}
		if _, exists := selections[group.Value]; exists {
			return nil, fmt.Errorf("%s contains duplicate group %q", recoverySelectionsConfigKey, group.Value)
		}
		selections[group.Value] = target.Value
	}
	return selections, nil
}
