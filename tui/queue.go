package main

import (
	"fmt"
	"slices"
	"strings"

	"github.com/charmbracelet/x/ansi"
)

type queueProject struct {
	projectHealth
	tickets []ticket
}

type queueEntry struct {
	project *queueProject
	ticket  ticket
}

func (m model) queueProjects() []queueProject {
	projects := make([]queueProject, 0, len(m.snapshot.Projects))
	index := make(map[string]int, len(m.snapshot.Projects))
	for _, health := range m.snapshot.Projects {
		index[health.Name] = len(projects)
		projects = append(projects, queueProject{projectHealth: health})
	}
	for _, row := range m.filtered() {
		if i, ok := index[row.Project]; ok {
			projects[i].tickets = append(projects[i].tickets, row)
		}
	}
	slices.SortFunc(projects, func(a, b queueProject) int { return strings.Compare(a.Name, b.Name) })
	return projects
}

func (m model) queueEntries() []queueEntry {
	rows := []queueEntry{}
	if len(m.snapshot.Projects) == 0 {
		for _, row := range m.filtered() {
			rows = append(rows, queueEntry{ticket: row})
		}
		return rows
	}
	query := m.filterQuery()
	for _, project := range m.queueProjects() {
		if query != "" && len(project.tickets) == 0 && !strings.Contains(strings.ToLower(project.Name), query) {
			continue
		}
		rows = append(rows, queueEntry{project: &project})
		if m.projectOpen(project.Name) {
			for _, row := range project.tickets {
				rows = append(rows, queueEntry{ticket: row})
			}
		}
	}
	return rows
}

func (m model) projectOpen(name string) bool {
	return m.filterQuery() != "" || !m.collapsed[name]
}

func (m model) entrySelected(row queueEntry) bool {
	if row.project != nil {
		return m.projectFocus == row.project.Name
	}
	return m.projectFocus == "" && m.selected == row.ticket.key()
}

func (m *model) selectEntry(row queueEntry) {
	if row.project == nil {
		m.selectTicket(row.ticket.key())
		return
	}
	m.selectTicket("")
	m.projectFocus = row.project.Name
	m.scroll = 0
}

func (m *model) toggleProject() bool {
	if m.projectFocus == "" || m.filterQuery() != "" {
		return false
	}
	for _, group := range m.queueProjects() {
		if group.Name != m.projectFocus || len(group.tickets) == 0 {
			continue
		}
		if m.collapsed == nil {
			m.collapsed = make(map[string]bool)
		}
		m.collapsed[m.projectFocus] = !m.collapsed[m.projectFocus]
		return true
	}
	return false
}

func (m *model) queueRight() {
	if m.projectFocus == "" {
		m.inspect = m.selected != ""
	} else if !m.projectOpen(m.projectFocus) {
		m.inspect = !m.toggleProject()
	} else {
		for _, row := range m.queueEntries() {
			if row.project == nil && row.ticket.Project == m.projectFocus {
				m.selectEntry(row)
				return
			}
		}
		m.inspect = true
	}
}

func (m *model) queueLeft() {
	if m.inspect {
		m.inspect = false
		return
	}
	if m.projectFocus != "" {
		if m.projectOpen(m.projectFocus) {
			m.toggleProject()
		}
		return
	}
	if row, ok := m.selectedTicket(); ok && row.Project != "" {
		m.selectTicket("")
		m.projectFocus = row.Project
	}
}

func (m model) projectLine(project queueProject, width int) string {
	selected := m.projectFocus == project.Name
	marker := "  "
	background, tone := m.palette.rail, m.palette.text
	if selected {
		marker, background = "> ", m.palette.selected
	}
	branch := "  "
	if len(project.tickets) > 0 {
		branch = m.glyph("▸ ", "+ ")
		if m.projectOpen(project.Name) {
			branch = m.glyph("▾ ", "- ")
		}
	}
	status := fmt.Sprint(len(project.tickets))
	if project.Err != nil {
		status, tone = "Offline", m.palette.warning
	}
	label := m.pad(marker+branch+clean(project.Name), width-1-ansi.StringWidth(status))
	return m.fill(label+" "+status, width, background, tone, true)
}

func (m model) projectLines(width int) []string {
	for _, project := range m.snapshot.Projects {
		if project.Name != m.projectFocus {
			continue
		}
		lines := []string{m.sectionHeading(project.Name, width), ""}
		if project.Err != nil {
			return m.appendField(lines, "Offline", project.Err.Error(), width)
		}
		counts := map[string]int{}
		for _, row := range m.tickets {
			if row.Project == project.Name {
				counts[row.Status]++
			}
		}
		if len(counts) == 0 {
			return append(lines, "  Connected · No active tickets")
		}
		countsText := fmt.Sprintf("%d running · %d retrying · %d blocked", counts["Running"], counts["Retrying"], counts["Blocked"])
		lines = m.appendField(lines, "Connected", countsText, width)
		return m.appendField(lines, "", "Open a ticket to see its current activity and agent.", width)
	}
	return []string{m.sectionHeading("INSPECTOR", width), "  Select a project or ticket"}
}
